import 'package:cloud_firestore/cloud_firestore.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import '../../../../database/firebase/firebase_database.dart';

/// Structured outcome of a remote cloud pull operation.
class CloudPullResult {
  final int mergedCount;
  final int failedCount;
  final int? maxServerTimestampMs;
  final bool succeeded;
  final Object? error;

  const CloudPullResult({
    this.mergedCount = 0,
    this.failedCount = 0,
    this.maxServerTimestampMs,
    this.succeeded = true,
    this.error,
  });

  /// True only when the Firestore query succeeded and every document merged cleanly.
  bool get isClean => succeeded && failedCount == 0;
}

/// Abstract base contract for processing database entities over Firebase Cloud sync.
abstract class CloudEntityProcessor {
  final Ref ref;

  CloudEntityProcessor(this.ref);

  /// Human readable entity name (e.g., 'workspace', 'folder', 'note')
  String get entityName;

  /// Firestore collection name (e.g., 'workspaces_manifest', 'folders', 'notes')
  String get collectionName;

  /// Dependency hierarchy rank (0 = Workspaces, 1 = Folders, 2 = Notes)
  int get dependencyLevel;

  /// Extracts a server-confirmed `cloudUpdatedAt` epoch-ms timestamp from [doc].
  /// Returns `null` for optimistic local writes (`hasPendingWrites`) or missing timestamps.
  static int? extractServerTimestampMs(DocumentSnapshot<Map<String, dynamic>> doc) {
    if (doc.metadata.hasPendingWrites) return null;
    final raw = doc.data()?['cloudUpdatedAt'];
    if (raw is Timestamp) {
      return raw.millisecondsSinceEpoch;
    }
    return null;
  }

  /// Pushes pending local changes for [targetWorkspaceId] to Firestore and marks them as cloud synced.
  /// Returns the number of items successfully pushed. Throws on failure so callers can avoid
  /// treating a failed push as a clean sync.
  Future<int> pushPendingChanges(NoteFirestoreDatabase firebaseDb, {String? targetWorkspaceId});

  /// Pulls remote changes from Firestore for [targetWorkspaceId] modified since [lastSyncTime] and merges into local DB.
  /// Returns a [CloudPullResult] reporting merged/failed counts, the max server timestamp seen, and query success.
  Future<CloudPullResult> pullRemoteChanges(
    NoteFirestoreDatabase firebaseDb,
    int lastSyncTime, {
    String? targetWorkspaceId,
  });

  /// Merges a single incoming document snapshot from a realtime stream into the local DB.
  Future<void> processIncomingCloudItem(Map<String, dynamic> data, {String? targetWorkspaceId});
}
