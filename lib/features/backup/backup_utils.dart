import 'dart:convert';
import 'package:uuid/uuid.dart';
import '../../core/helpers/time_helper.dart';
import '../../database/drift/local_database.dart';

class BackupPreviewResult {
  final int notesCount;
  final int foldersCount;
  final DateTime? exportedAt;
  final String? appName;
  final String detectedFormat;
  final String? parseError;
  final List<Map<String, dynamic>> rawFolderMaps;
  final List<Map<String, dynamic>> rawNoteMaps;

  BackupPreviewResult({
    required this.notesCount,
    required this.foldersCount,
    this.exportedAt,
    this.appName,
    this.detectedFormat = '',
    this.parseError,
    required this.rawFolderMaps,
    required this.rawNoteMaps,
  });
}

class BackupUtils {
  static const _uuid = Uuid();

  static const int defaultNoteColor = 0xFFFFFFFF;
  static const int _maxTextLength = 255;

  static const Set<String> _folderListKeys = {
    'folders',
    'notebooks',
    'categories',
  };

  static const Set<String> _noteListKeys = {
    'notes',
    'data',
    'items',
    'records',
    'entries',
  };

  static const Set<String> _noteContentOrTitleKeys = {
    'title',
    'heading',
    'subject',
    'header',
    'content',
    'body',
    'text',
    'note',
    'description',
    'markdown',
    'message',
    'details',
    'value',
  };

  static const List<String> _noteUuidAliases = ['uuid', 'id', 'noteid'];
  static const List<String> _noteTitleAliases = ['title', 'heading', 'subject', 'header', 'name'];
  static const List<String> _noteContentAliases = [
    'content',
    'body',
    'text',
    'note',
    'description',
    'markdown',
    'message',
    'details',
    'value',
  ];
  static const List<String> _noteFolderIdAliases = ['folderid', 'notebookid', 'categoryid'];
  static const List<String> _noteFolderNameAliases = ['foldername', 'folder', 'notebook', 'category', 'group'];
  static const List<String> _noteColorAliases = ['color', 'colour', 'bgcolor'];
  static const List<String> _noteTagsAliases = ['tags', 'labels', 'tag'];

  static const List<String> _folderUuidAliases = ['uuid', 'id', 'folderid'];
  static const List<String> _folderNameAliases = ['name', 'foldername', 'title', 'label'];
  static const List<String> _folderColorAliases = ['colorindex', 'color', 'colour'];

  static const List<String> _createdAtAliases = ['createdat', 'created', 'date', 'timestamp', 'createdtime', 'createddate'];
  static const List<String> _updatedAtAliases = ['updatedat', 'updated', 'modified', 'modifiedat', 'lastmodified', 'updatedtime', 'modifieddate'];
  static const List<String> _pinnedAtAliases = ['pinnedat', 'pinnedtime'];
  static const List<String> _archivedAtAliases = ['archivedat', 'archivedtime'];
  static const List<String> _lockedAtAliases = ['lockedat', 'lockedtime'];
  static const List<String> _reminderAtAliases = ['reminderat', 'remindertime', 'reminder'];
  static const List<String> _deletedAtAliases = ['deletedat', 'deletedtime'];
  static const List<String> _updateCounterAliases = ['updatecounter', 'versioncounter', 'revision'];

  /// Removes leading UTF-8 BOM (`\uFEFF`) characters if present.
  static String stripBom(String input) {
    var result = input;
    while (result.startsWith('\uFEFF')) {
      result = result.substring(1);
    }
    return result;
  }

  /// Safely converts various date/timestamp formats (int epoch ms, String, DateTime) into UTC DateTime.
  static DateTime? parseToDateTime(dynamic input) {
    if (input == null) return null;
    if (input is String) {
      final trimmed = input.trim();
      if (trimmed.isEmpty || trimmed == 'null') return null;
      return TimeHelper.parseToUtcDateTime(trimmed);
    }
    return TimeHelper.parseToUtcDateTime(input);
  }

  /// Safely converts various date/timestamp formats into ISO 8601 String.
  static String? parseToIso8601String(dynamic input) {
    final dt = parseToDateTime(input);
    return dt?.toIso8601String();
  }

  /// Normalizes a map key for case-, underscore-, hyphen-, and space-insensitive matching.
  static String normalizeKey(String key) {
    return key.trim().toLowerCase().replaceAll(RegExp(r'[_\-\s]'), '');
  }

  static Map<String, dynamic> _buildNormalizedLookup(Map<String, dynamic> map) {
    final normalized = <String, dynamic>{};
    for (final entry in map.entries) {
      final key = normalizeKey(entry.key);
      if (key.isEmpty) continue;
      // Preserve first non-null value if multiple keys normalize identically.
      if (!normalized.containsKey(key) || normalized[key] == null) {
        normalized[key] = entry.value;
      }
    }
    return normalized;
  }

  static dynamic _pickValue(Map<String, dynamic> normalized, List<String> aliases) {
    for (final alias in aliases) {
      if (normalized.containsKey(alias) && normalized[alias] != null) {
        return normalized[alias];
      }
    }
    return null;
  }

  static String? parseNonEmptyString(dynamic input) {
    if (input == null) return null;
    final trimmed = input.toString().trim();
    if (trimmed.isEmpty || trimmed.toLowerCase() == 'null') return null;
    return trimmed;
  }

  static String parseContentString(dynamic input) {
    if (input == null) return '';
    if (input is String) {
      return input.trim().toLowerCase() == 'null' ? '' : input;
    }
    if (input is Map || input is List) {
      return jsonEncode(input);
    }
    return input.toString();
  }

  static int? parseInt(dynamic input) {
    if (input == null) return null;
    if (input is int) return input;
    if (input is num) return input.toInt();
    final trimmed = input.toString().trim();
    if (trimmed.isEmpty || trimmed.toLowerCase() == 'null') return null;
    return int.tryParse(trimmed) ?? double.tryParse(trimmed)?.toInt();
  }

  static bool parseBool(dynamic input) {
    if (input == null) return false;
    if (input is bool) return input;
    if (input is num) return input != 0;
    final lower = input.toString().trim().toLowerCase();
    return lower == 'true' || lower == '1' || lower == 'yes' || lower == 'y';
  }

  static int parseColor(dynamic input, {int fallback = defaultNoteColor}) {
    if (input == null) return fallback;
    if (input is int) return input;
    final trimmed = input.toString().trim();
    if (trimmed.isEmpty || trimmed.toLowerCase() == 'null') return fallback;

    final asInt = int.tryParse(trimmed);
    if (asInt != null) return asInt;

    String hex = trimmed;
    if (hex.startsWith('#')) {
      hex = hex.substring(1);
    } else if (hex.toLowerCase().startsWith('0x')) {
      hex = hex.substring(2);
    }

    if (hex.length == 3) {
      hex = '${hex[0]}${hex[0]}${hex[1]}${hex[1]}${hex[2]}${hex[2]}';
    }
    if (hex.length == 6) {
      hex = 'FF$hex';
    }
    if (hex.length == 8) {
      return int.tryParse(hex, radix: 16) ?? fallback;
    }
    return fallback;
  }

  static String? parseTags(dynamic input) {
    if (input == null) return null;
    if (input is List) {
      final joined = input
          .map((e) => parseNonEmptyString(e))
          .whereType<String>()
          .join(', ');
      return joined.isEmpty ? null : joined;
    }
    return parseNonEmptyString(input);
  }

  static List<Map<String, dynamic>> _extractMapList(dynamic value) {
    if (value is! List) return [];
    final results = <Map<String, dynamic>>[];
    for (final item in value) {
      if (item is Map) {
        results.add(Map<String, dynamic>.from(item));
      }
    }
    return results;
  }

  static String _clampLength(String value, int maxLength) {
    if (value.length <= maxLength) return value;
    return value.substring(0, maxLength);
  }

  /// Extracts normalized folder reference (`folderId` / `folderName`) from a raw note map.
  static ({String? folderId, String? folderName}) extractNoteFolderRef(Map<String, dynamic> rawMap) {
    final norm = _buildNormalizedLookup(rawMap);
    return (
      folderId: parseNonEmptyString(_pickValue(norm, _noteFolderIdAliases)),
      folderName: parseNonEmptyString(_pickValue(norm, _noteFolderNameAliases)),
    );
  }

  /// Extracts the creation timestamp from a raw note or folder map using key aliases.
  static DateTime? extractCreatedAt(Map<String, dynamic> rawMap) {
    final norm = _buildNormalizedLookup(rawMap);
    return parseToDateTime(_pickValue(norm, _createdAtAliases));
  }

  /// Extracts the update timestamp from a raw note or folder map using key aliases.
  static DateTime? extractUpdatedAt(Map<String, dynamic> rawMap) {
    final norm = _buildNormalizedLookup(rawMap);
    return parseToDateTime(_pickValue(norm, _updatedAtAliases));
  }

  /// Returns true if a raw note map has no meaningful text, encrypted payload, or explicit UUID.
  static bool isBlankNoteMap(Map<String, dynamic> rawMap) {
    final norm = _buildNormalizedLookup(rawMap);
    final uuid = parseNonEmptyString(_pickValue(norm, _noteUuidAliases));
    final title = parseContentString(_pickValue(norm, _noteTitleAliases)).trim();
    final content = parseContentString(_pickValue(norm, _noteContentAliases)).trim();
    final encryptedPayload = parseNonEmptyString(_pickValue(norm, ['encryptedpayload']));
    return uuid == null && title.isEmpty && content.isEmpty && encryptedPayload == null;
  }

  /// Inspects raw backup file content (JSON, CSV, or TSV) and returns parsed maps plus metadata.
  static BackupPreviewResult inspectBackupFile(String fileString, String fileExtension) {
    List<Map<String, dynamic>> rawFolderMaps = [];
    List<Map<String, dynamic>> rawNoteMaps = [];
    DateTime? exportedAt;
    String? appName;
    String? parseError;

    final cleaned = stripBom(fileString).trim();
    if (cleaned.isEmpty) {
      return BackupPreviewResult(
        notesCount: 0,
        foldersCount: 0,
        parseError: 'The selected file is empty.',
        rawFolderMaps: const [],
        rawNoteMaps: const [],
      );
    }

    final ext = fileExtension.toLowerCase().replaceAll('.', '').trim();
    final isJson = ext == 'json' ||
        (ext != 'csv' && ext != 'tsv' && (cleaned.startsWith('{') || cleaned.startsWith('[')));
    final detectedFormat = isJson ? 'json' : (ext == 'tsv' ? 'tsv' : 'csv');

    if (isJson) {
      try {
        final decoded = jsonDecode(cleaned);
        if (decoded is Map) {
          final topMap = Map<String, dynamic>.from(decoded);
          final topNorm = _buildNormalizedLookup(topMap);
          appName = parseNonEmptyString(_pickValue(topNorm, ['appname', 'app']));
          exportedAt = parseToDateTime(_pickValue(topNorm, ['exportedat', 'timestamp']));

          bool matchedListKey = false;
          for (final entry in topMap.entries) {
            final key = normalizeKey(entry.key);
            if (_folderListKeys.contains(key) && entry.value is List) {
              rawFolderMaps.addAll(_extractMapList(entry.value));
              matchedListKey = true;
            } else if (_noteListKeys.contains(key) && entry.value is List) {
              rawNoteMaps.addAll(_extractMapList(entry.value));
              matchedListKey = true;
            }
          }

          // Fallback: top-level single note object (e.g. {"title": "Hi", "content": "Hello"}).
          if (!matchedListKey) {
            final hasNoteKey = topNorm.keys.any(_noteContentOrTitleKeys.contains);
            if (hasNoteKey) {
              rawNoteMaps.add(topMap);
            } else {
              parseError = 'No recognizable notes or folders found in JSON.';
            }
          }
        } else if (decoded is List) {
          rawNoteMaps = _extractMapList(decoded);
          if (rawNoteMaps.isEmpty) {
            // Fallback: list of plain strings (e.g. ["buy milk", "call mom"]).
            for (final item in decoded) {
              if (item is String && item.trim().isNotEmpty) {
                rawNoteMaps.add({'title': '', 'content': item});
              }
            }
          }
          if (rawNoteMaps.isEmpty && decoded.isNotEmpty) {
            parseError = 'JSON array does not contain recognizable note objects.';
          }
        } else {
          parseError = 'Unsupported JSON root structure.';
        }
      } on FormatException catch (e) {
        parseError = 'Invalid JSON: ${e.message}';
      } catch (e) {
        parseError = 'Failed to parse JSON: $e';
      }
    } else {
      final csvMaps = parseCsvToMaps(
        cleaned,
        delimiter: ext == 'tsv' ? '\t' : null,
      );
      if (csvMaps.isNotEmpty) {
        final firstNormalizedKeys = csvMaps.first.keys.map(normalizeKey).toSet();
        final hasFolderNameKey =
            firstNormalizedKeys.contains('name') || firstNormalizedKeys.contains('foldername');
        final hasNoteKey = firstNormalizedKeys.any(_noteContentOrTitleKeys.contains);

        if (hasFolderNameKey && !hasNoteKey) {
          rawFolderMaps = csvMaps;
        } else {
          rawNoteMaps = csvMaps;
        }
      } else {
        parseError = 'No valid rows found in CSV file.';
      }
    }

    // Drop completely blank note rows so preview counts match what will be imported.
    rawNoteMaps = rawNoteMaps.where((m) => !isBlankNoteMap(m)).toList();

    return BackupPreviewResult(
      notesCount: rawNoteMaps.length,
      foldersCount: rawFolderMaps.length,
      exportedAt: exportedAt,
      appName: appName,
      detectedFormat: detectedFormat,
      parseError: parseError,
      rawFolderMaps: rawFolderMaps,
      rawNoteMaps: rawNoteMaps,
    );
  }

  /// Encodes list of maps into RFC-4180 compliant CSV string.
  static String encodeCsv(List<String> headers, List<Map<String, dynamic>> rows) {
    final StringBuffer buffer = StringBuffer();

    buffer.writeln(headers.map(_escapeCsvCell).join(','));

    for (var row in rows) {
      final line = headers.map((header) {
        final val = row[header];
        if (val == null) return '';
        return _escapeCsvCell(val.toString());
      }).join(',');
      buffer.writeln(line);
    }

    return buffer.toString();
  }

  static String _escapeCsvCell(String input) {
    final String escaped = input.replaceAll('"', '""');
    if (escaped.contains(',') ||
        escaped.contains('\n') ||
        escaped.contains('\r') ||
        escaped.contains('"')) {
      return '"$escaped"';
    }
    return escaped;
  }

  /// Detects the most likely CSV delimiter (`,`, `;`, or `\t`) from the first line outside quotes.
  static String detectCsvDelimiter(String input) {
    final cleaned = stripBom(input);
    bool inQuotes = false;
    int commas = 0;
    int semicolons = 0;
    int tabs = 0;

    for (int i = 0; i < cleaned.length; i++) {
      final char = cleaned[i];
      if (char == '"') {
        if (inQuotes && i + 1 < cleaned.length && cleaned[i + 1] == '"') {
          i++;
        } else {
          inQuotes = !inQuotes;
        }
      } else if (!inQuotes) {
        if (char == '\n' || char == '\r') {
          if (commas > 0 || semicolons > 0 || tabs > 0) break;
        } else if (char == ',') {
          commas++;
        } else if (char == ';') {
          semicolons++;
        } else if (char == '\t') {
          tabs++;
        }
      }
    }

    if (tabs > commas && tabs >= semicolons) return '\t';
    if (semicolons > commas && semicolons > tabs) return ';';
    return ',';
  }

  /// RFC-4180 compliant CSV parser handling BOM, custom delimiters, escaped quotes, and multiline cells.
  static List<List<String>> parseCsvToRows(String input, {String? delimiter}) {
    final cleaned = stripBom(input);
    final sep = delimiter ?? detectCsvDelimiter(cleaned);

    final rows = <List<String>>[];
    final currentCell = StringBuffer();
    final currentRow = <String>[];
    bool inQuotes = false;

    for (int i = 0; i < cleaned.length; i++) {
      final char = cleaned[i];

      if (inQuotes) {
        if (char == '"') {
          if (i + 1 < cleaned.length && cleaned[i + 1] == '"') {
            currentCell.write('"');
            i++;
          } else {
            inQuotes = false;
          }
        } else {
          currentCell.write(char);
        }
      } else {
        if (char == '"' && currentCell.isEmpty) {
          inQuotes = true;
        } else if (char == sep) {
          currentRow.add(currentCell.toString());
          currentCell.clear();
        } else if (char == '\n' || char == '\r') {
          if (char == '\r' && i + 1 < cleaned.length && cleaned[i + 1] == '\n') {
            i++;
          }
          currentRow.add(currentCell.toString());
          currentCell.clear();
          if (currentRow.any((cell) => cell.trim().isNotEmpty)) {
            rows.add(List.from(currentRow));
          }
          currentRow.clear();
        } else {
          currentCell.write(char);
        }
      }
    }

    if (currentCell.isNotEmpty || currentRow.isNotEmpty) {
      currentRow.add(currentCell.toString());
      if (currentRow.any((cell) => cell.trim().isNotEmpty)) {
        rows.add(currentRow);
      }
    }

    return rows;
  }

  /// Parses CSV rows into raw string Maps keyed by trimmed header names.
  /// Values are intentionally kept as strings so numeric titles like `"007"` are never corrupted.
  static List<Map<String, dynamic>> parseCsvToMaps(String csvString, {String? delimiter}) {
    final rows = parseCsvToRows(csvString, delimiter: delimiter);
    if (rows.length < 2) return [];

    final headers = rows.first.map((h) => stripBom(h).trim()).toList();
    final List<Map<String, dynamic>> results = [];

    for (int i = 1; i < rows.length; i++) {
      final row = rows[i];
      final Map<String, dynamic> rowMap = {};
      bool hasValue = false;

      for (int j = 0; j < headers.length; j++) {
        final header = headers[j];
        if (header.isEmpty || j >= row.length) continue;

        final val = row[j];
        final trimmedVal = val.trim();
        if (trimmedVal.isEmpty || trimmedVal.toLowerCase() == 'null') {
          rowMap[header] = null;
        } else {
          rowMap[header] = val;
          hasValue = true;
        }
      }

      if (hasValue) {
        results.add(rowMap);
      }
    }

    return results;
  }

  /// Adjusts timestamps in folder/note maps so creation/update timestamps end at `now`
  /// while preserving original relative creation order with 1s increments (matching
  /// SQLite/Drift's second-granularity DateTime storage).
  static void applyFreshTimestamps({
    required List<Map<String, dynamic>> folderMaps,
    required List<Map<String, dynamic>> noteMaps,
  }) {
    final baseNow = DateTime.now().toUtc();
    final total = folderMaps.length + noteMaps.length;
    if (total == 0) return;
    final start = baseNow.subtract(Duration(seconds: total - 1));

    if (folderMaps.isNotEmpty) {
      folderMaps.sort((a, b) => _compareTimestamps(extractCreatedAt(a), extractCreatedAt(b)));
      for (int i = 0; i < folderMaps.length; i++) {
        final newTime = start.add(Duration(seconds: i)).toIso8601String();
        folderMaps[i]['createdAt'] = newTime;
        folderMaps[i]['updatedAt'] = newTime;
      }
    }

    if (noteMaps.isNotEmpty) {
      noteMaps.sort((a, b) => _compareTimestamps(extractCreatedAt(a), extractCreatedAt(b)));
      final noteStart = start.add(Duration(seconds: folderMaps.length));
      for (int i = 0; i < noteMaps.length; i++) {
        final newTime = noteStart.add(Duration(seconds: i)).toIso8601String();
        noteMaps[i]['createdAt'] = newTime;
        noteMaps[i]['updatedAt'] = newTime;
      }
    }
  }

  /// Generates new unique UUIDs for folders and notes, remapping folderId references.
  static void prepareForDuplicateImport({
    required List<Map<String, dynamic>> folderMaps,
    required List<Map<String, dynamic>> noteMaps,
  }) {
    final Map<String, String> uuidRemap = {};

    for (var fMap in folderMaps) {
      final norm = _buildNormalizedLookup(fMap);
      final oldUuid = parseNonEmptyString(_pickValue(norm, _folderUuidAliases));
      final newUuid = _uuid.v4();
      if (oldUuid != null) {
        uuidRemap[oldUuid] = newUuid;
      }
      fMap['uuid'] = newUuid;
    }

    for (var nMap in noteMaps) {
      nMap['uuid'] = _uuid.v4();
      final oldFolderId = extractNoteFolderRef(nMap).folderId;
      if (oldFolderId != null && uuidRemap.containsKey(oldFolderId)) {
        nMap['folderId'] = uuidRemap[oldFolderId];
      }
    }
  }

  static int _compareTimestamps(DateTime? dtA, DateTime? dtB) {
    if (dtA == null && dtB == null) return 0;
    if (dtA == null) return -1;
    if (dtB == null) return 1;
    return dtA.compareTo(dtB);
  }

  /// Converts any loosely structured folder map into a valid [Folder] ready for import.
  static Folder sanitizeFolder(
    Map<String, dynamic> rawMap, {
    String? overrideUuid,
    DateTime? overrideTimestamp,
  }) {
    final norm = _buildNormalizedLookup(rawMap);
    final now = DateTime.now().toUtc();

    final uuid = overrideUuid ??
        parseNonEmptyString(_pickValue(norm, _folderUuidAliases)) ??
        _uuid.v4();

    final rawName = parseNonEmptyString(_pickValue(norm, _folderNameAliases)) ?? 'Imported Folder';
    final name = _clampLength(rawName, _maxTextLength);

    final colorIndex = parseInt(_pickValue(norm, _folderColorAliases)) ?? 0;

    final createdAt = overrideTimestamp ??
        parseToDateTime(_pickValue(norm, _createdAtAliases)) ??
        now;
    final updatedAt = overrideTimestamp ??
        parseToDateTime(_pickValue(norm, _updatedAtAliases)) ??
        createdAt;

    DateTime? pinnedAt = parseToDateTime(_pickValue(norm, _pinnedAtAliases));
    if (pinnedAt == null &&
        (parseBool(norm['ispinned']) || parseBool(norm['pinned']))) {
      pinnedAt = now;
    }

    return Folder(
      uuid: uuid,
      name: name,
      colorIndex: colorIndex,
      ownerUid: parseNonEmptyString(norm['owneruid']),
      createdAt: createdAt,
      updatedAt: updatedAt,
      deletedAt: parseToDateTime(_pickValue(norm, _deletedAtAliases)),
      pinnedAt: pinnedAt,
      updateCounter: parseInt(_pickValue(norm, _updateCounterAliases)) ?? 1,
      hlc: parseNonEmptyString(norm['hlc']),
      cloudSyncStatus: 0,
      localSyncStatus: 0,
      isHardDeleted: false,
      localSeq: 0,
      creationPlatform: parseNonEmptyString(norm['creationplatform']),
      creationDevice: parseNonEmptyString(norm['creationdevice']),
      lastEditedPlatform: parseNonEmptyString(norm['lasteditedplatform']),
      lastEditedDevice: parseNonEmptyString(norm['lastediteddevice']),
      deletedPlatform: parseNonEmptyString(norm['deletedplatform']),
      deletedDevice: parseNonEmptyString(norm['deleteddevice']),
    );
  }

  /// Converts any loosely structured note map (even with only `title`/`content`) into a valid [Note].
  static Note sanitizeNote(
    Map<String, dynamic> rawMap, {
    String? overrideUuid,
    String? overrideFolderId,
    DateTime? overrideTimestamp,
  }) {
    final norm = _buildNormalizedLookup(rawMap);
    final now = DateTime.now().toUtc();

    final uuid = overrideUuid ??
        parseNonEmptyString(_pickValue(norm, _noteUuidAliases)) ??
        _uuid.v4();

    String title = parseContentString(_pickValue(norm, _noteTitleAliases));
    String content = parseContentString(_pickValue(norm, _noteContentAliases));

    // Avoid Drift max-length (255) failure without losing text when content is empty.
    if (title.length > _maxTextLength) {
      if (content.trim().isEmpty) {
        content = title;
      }
      title = _clampLength(title, _maxTextLength);
    }

    final folderId = overrideFolderId ??
        parseNonEmptyString(_pickValue(norm, _noteFolderIdAliases));

    final color = parseColor(_pickValue(norm, _noteColorAliases));
    final tags = parseTags(_pickValue(norm, _noteTagsAliases));

    final createdAt = overrideTimestamp ??
        parseToDateTime(_pickValue(norm, _createdAtAliases)) ??
        now;
    final updatedAt = overrideTimestamp ??
        parseToDateTime(_pickValue(norm, _updatedAtAliases)) ??
        createdAt;

    DateTime? pinnedAt = parseToDateTime(_pickValue(norm, _pinnedAtAliases));
    if (pinnedAt == null &&
        (parseBool(norm['ispinned']) || parseBool(norm['pinned']))) {
      pinnedAt = now;
    }

    DateTime? archivedAt = parseToDateTime(_pickValue(norm, _archivedAtAliases));
    if (archivedAt == null &&
        (parseBool(norm['isarchived']) || parseBool(norm['archived']))) {
      archivedAt = now;
    }

    DateTime? lockedAt = parseToDateTime(_pickValue(norm, _lockedAtAliases));
    if (lockedAt == null &&
        (parseBool(norm['islocked']) || parseBool(norm['locked']))) {
      lockedAt = now;
    }

    return Note(
      uuid: uuid,
      title: title,
      content: content,
      color: color,
      schemaVersion: parseInt(norm['schemaversion']) ?? 1,
      contentVersion: parseInt(norm['contentversion']) ?? 1,
      pinnedAt: pinnedAt,
      archivedAt: archivedAt,
      lockedAt: lockedAt,
      encryptedPayload: parseNonEmptyString(norm['encryptedpayload']),
      encryptionIv: parseNonEmptyString(norm['encryptioniv']),
      localAttachmentPath: parseNonEmptyString(norm['localattachmentpath']),
      cloudAttachmentUrl: parseNonEmptyString(norm['cloudattachmenturl']),
      folderId: folderId,
      tags: tags,
      reminderAt: parseToDateTime(_pickValue(norm, _reminderAtAliases)),
      reminderRepeatMode: parseNonEmptyString(norm['reminderrepeatmode']),
      reminderCustomDays: parseNonEmptyString(norm['remindercustomdays']),
      ownerUid: parseNonEmptyString(norm['owneruid']),
      createdAt: createdAt,
      updatedAt: updatedAt,
      deletedAt: parseToDateTime(_pickValue(norm, _deletedAtAliases)),
      updateCounter: parseInt(_pickValue(norm, _updateCounterAliases)) ?? 1,
      hlc: parseNonEmptyString(norm['hlc']),
      cloudSyncStatus: 0,
      localSyncStatus: 0,
      isHardDeleted: false,
      localSeq: 0,
      creationPlatform: parseNonEmptyString(norm['creationplatform']),
      creationDevice: parseNonEmptyString(norm['creationdevice']),
      lastEditedPlatform: parseNonEmptyString(norm['lasteditedplatform']),
      lastEditedDevice: parseNonEmptyString(norm['lastediteddevice']),
      deletedPlatform: parseNonEmptyString(norm['deletedplatform']),
      deletedDevice: parseNonEmptyString(norm['deleteddevice']),
    );
  }
}
