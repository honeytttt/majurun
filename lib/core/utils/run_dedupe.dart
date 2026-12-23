import 'dart:math' show max;

/// Display-time safety net against phone + watch duplicates.
///
/// An imported run (Apple Health / Health Connect / Strava — `isExternal`)
/// is treated as a copy of a MajuRun-recorded run when both are on the same
/// local calendar day and their distances are within 15%. Such imports are
/// left out of lists and totals; nothing is deleted.
///
/// Deliberately independent of start/end times, which differ between
/// sources (imports store the workout start, MajuRun stores the save time).
/// Trade-off: a genuinely separate watch-only run on the same day with
/// nearly the same distance as a phone run would be hidden too — rare, and
/// the workout itself stays in Health.
class RunDedupe {
  RunDedupe._();

  static List<T> withoutDuplicateImports<T>(
    List<T> runs, {
    required bool Function(T run) isImport,
    required DateTime? Function(T run) date,
    required double Function(T run) km,
  }) {
    final nativeKmByDay = <String, List<double>>{};
    for (final run in runs) {
      if (isImport(run)) continue;
      final d = date(run);
      if (d == null) continue;
      nativeKmByDay.putIfAbsent(_dayKey(d), () => []).add(km(run));
    }
    if (nativeKmByDay.isEmpty) return runs;

    return runs.where((run) {
      if (!isImport(run)) return true;
      final d = date(run);
      final importKm = km(run);
      if (d == null || importKm <= 0) return true;
      final natives = nativeKmByDay[_dayKey(d)];
      if (natives == null) return true;
      return !natives.any(
          (n) => n > 0 && (n - importKm).abs() <= 0.15 * max(n, importKm));
    }).toList();
  }

  /// Convenience for raw Firestore `training_history` maps
  /// (`isExternal`, `completedAt`, `distanceKm`).
  static List<T> withoutDuplicateImportDocs<T>(
    List<T> docs,
    Map<String, dynamic> Function(T doc) data,
  ) =>
      withoutDuplicateImports<T>(
        docs,
        isImport: (doc) => data(doc)['isExternal'] == true,
        date: (doc) => toDate(data(doc)['completedAt']),
        km: (doc) => (data(doc)['distanceKm'] as num?)?.toDouble() ?? 0,
      );

  /// Accepts Firestore Timestamp (anything with toDate()), DateTime or ISO string.
  static DateTime? toDate(dynamic raw) {
    if (raw == null) return null;
    if (raw is DateTime) return raw;
    if (raw is String) return DateTime.tryParse(raw);
    try {
      return (raw as dynamic).toDate() as DateTime;
    } catch (_) {
      return null;
    }
  }

  static String _dayKey(DateTime d) {
    final l = d.toLocal();
    return '${l.year}-${l.month}-${l.day}';
  }
}
