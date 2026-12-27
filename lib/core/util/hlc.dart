import 'package:flutter/foundation.dart';

/// Hybrid Logical Clock (HLC) helper for NoteIt.
///
/// Combines physical UTC wall clock time (fixed 6-digit microsecond precision),
/// a logical monotonic counter, and a unique device identifier into a sortable string:
/// `2026-03-30T15:00:00.000000Z_000001_DESKTOP-ABC`
///
/// Using fixed-width fractional digits guarantees identical lexicographical
/// ordering across Dart VM (Android/iOS/Desktop) and Web (where
/// `DateTime.toIso8601String()` otherwise truncates to 3-digit milliseconds).
@immutable
class Hlc implements Comparable<Hlc> {
  static final RegExp _utcIsoRegex = RegExp(
    r'^(\d{4}-\d{2}-\d{2}T\d{2}:\d{2}:\d{2})(?:\.(\d+))?Z$',
  );

  final DateTime physicalTime;
  final int counter;
  final String deviceId;

  const Hlc({
    required this.physicalTime,
    required this.counter,
    required this.deviceId,
  });

  /// Formats [dateTime] in UTC with fixed 6-digit microsecond precision:
  /// `YYYY-MM-DDTHH:MM:SS.uuuuuuZ`.
  static String formatTimestamp(DateTime dateTime) {
    final utc = dateTime.toUtc();
    final year = utc.year.toString().padLeft(4, '0');
    final month = utc.month.toString().padLeft(2, '0');
    final day = utc.day.toString().padLeft(2, '0');
    final hour = utc.hour.toString().padLeft(2, '0');
    final minute = utc.minute.toString().padLeft(2, '0');
    final second = utc.second.toString().padLeft(2, '0');
    final micros = (utc.millisecond * 1000 + utc.microsecond).toString().padLeft(6, '0');
    return '$year-$month-${day}T$hour:$minute:$second.${micros}Z';
  }

  /// Normalizes a legacy UTC HLC string (e.g. 0- or 3-digit fractional seconds)
  /// to fixed 6-digit microsecond precision for safe lexicographical comparison.
  static String? _normalizePackedHlc(String hlcString) {
    final parts = hlcString.split('_');
    if (parts.length < 3) return null;

    final match = _utcIsoRegex.firstMatch(parts[0]);
    if (match == null) return null;

    final counter = int.tryParse(parts[1]);
    if (counter == null) return null;

    final base = match.group(1)!;
    final fraction = match.group(2) ?? '';
    final fixedMicros = fraction.padRight(6, '0').substring(0, 6);
    final paddedCounter = counter.toString().padLeft(6, '0');
    final deviceId = parts.sublist(2).join('_');
    return '$base.${fixedMicros}Z_${paddedCounter}_$deviceId';
  }

  /// Formats the HLC into a standardized, fixed-width sortable string.
  String pack() {
    final isoString = formatTimestamp(physicalTime);
    final paddedCounter = counter.toString().padLeft(6, '0');
    final sanitizedDeviceId = deviceId.replaceAll('_', '-');
    return '${isoString}_${paddedCounter}_$sanitizedDeviceId';
  }

  @override
  String toString() => pack();

  /// Generates a fresh HLC string for the local device.
  ///
  /// Protects against wall-clock skew by ensuring physical time is at least
  /// [lastKnownTime] + 1ms if system clock was set backwards.
  static String generate({
    required String deviceId,
    int counter = 1,
    DateTime? lastKnownTime,
  }) {
    var nowUtc = DateTime.now().toUtc();

    if (lastKnownTime != null && nowUtc.isBefore(lastKnownTime)) {
      nowUtc = lastKnownTime.add(const Duration(milliseconds: 1));
    }

    final hlc = Hlc(
      physicalTime: nowUtc,
      counter: counter,
      deviceId: deviceId,
    );

    return hlc.pack();
  }

  /// Computes the next strictly greater HLC string when generating a local event
  /// after having observed [lastObservedHlc] (either local or received from a peer).
  ///
  /// Implements the send/local-event rule of Hybrid Logical Clocks so a peer with
  /// a fast clock cannot permanently shadow subsequent edits from other devices.
  static String receive({
    required String deviceId,
    String? lastObservedHlc,
    DateTime? now,
    int minCounter = 1,
  }) {
    final nowUtc = (now ?? DateTime.now()).toUtc();
    final remote = parse(lastObservedHlc);

    if (remote == null || nowUtc.isAfter(remote.physicalTime)) {
      return Hlc(
        physicalTime: nowUtc,
        counter: minCounter,
        deviceId: deviceId,
      ).pack();
    }

    // Wall clock is equal to or behind the highest observed HLC:
    // keep the max physical time and strictly advance the logical counter.
    final nextCounter = (remote.counter >= minCounter ? remote.counter : minCounter) + 1;
    return Hlc(
      physicalTime: remote.physicalTime,
      counter: nextCounter,
      deviceId: deviceId,
    ).pack();
  }

  /// Parses an HLC string back into an [Hlc] object.
  static Hlc? parse(String? hlcString) {
    if (hlcString == null || hlcString.isEmpty) return null;

    final parts = hlcString.split('_');
    if (parts.length < 3) return null;

    try {
      final physicalTime = DateTime.parse(parts[0]).toUtc();
      final counter = int.parse(parts[1]);
      final deviceId = parts.sublist(2).join('_');

      return Hlc(
        physicalTime: physicalTime,
        counter: counter,
        deviceId: deviceId,
      );
    } catch (_) {
      return null;
    }
  }

  /// Compares two HLC strings deterministically.
  /// Normalizes UTC fractional precision so legacy 0-/3-digit Web strings
  /// sort accurately against 6-digit VM strings.
  /// Returns > 0 if [hlcA] is newer than [hlcB].
  static int compareStrings(String? hlcA, String? hlcB) {
    if (hlcA == null && hlcB == null) return 0;
    if (hlcA == null) return -1;
    if (hlcB == null) return 1;

    final normA = _normalizePackedHlc(hlcA);
    final normB = _normalizePackedHlc(hlcB);
    if (normA != null && normB != null) {
      return normA.compareTo(normB);
    }

    final parsedA = parse(hlcA);
    final parsedB = parse(hlcB);
    if (parsedA != null && parsedB != null) {
      return parsedA.compareTo(parsedB);
    }

    return hlcA.compareTo(hlcB);
  }

  @override
  int compareTo(Hlc other) {
    final timeComp = physicalTime.compareTo(other.physicalTime);
    if (timeComp != 0) return timeComp;

    final counterComp = counter.compareTo(other.counter);
    if (counterComp != 0) return counterComp;

    return deviceId.compareTo(other.deviceId);
  }

  @override
  bool operator ==(Object other) {
    if (identical(this, other)) return true;
    return other is Hlc &&
        other.physicalTime == physicalTime &&
        other.counter == counter &&
        other.deviceId == deviceId;
  }

  @override
  int get hashCode => Object.hash(physicalTime, counter, deviceId);
}
