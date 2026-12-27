import 'package:drift/drift.dart';

/// Stores local-only sync metadata (monotonic sequence counters, cloud push
/// cursors, and max-seen HLC) inside the same SQLite database so sequence
/// increments commit atomically with entity writes.
class SyncMeta extends Table {
  TextColumn get key => text()();
  IntColumn get intValue => integer().withDefault(const Constant(0))();
  TextColumn get textValue => text().nullable()();

  @override
  Set<Column> get primaryKey => {key};
}

class SyncMetaKeys {
  SyncMetaKeys._();

  static const String notesSeq = 'notes_seq';
  static const String foldersSeq = 'folders_seq';
  static const String cloudLastPushedNotesSeq = 'cloud_last_pushed_notes_seq';
  static const String cloudLastPushedFoldersSeq = 'cloud_last_pushed_folders_seq';
  static const String maxSeenHlc = 'max_seen_hlc';
}
