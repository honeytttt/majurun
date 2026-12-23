import 'dart:math' show max;

import 'package:health/health.dart';
import 'package:firebase_auth/firebase_auth.dart';
import 'package:cloud_firestore/cloud_firestore.dart';
import 'package:flutter/foundation.dart' show kIsWeb, defaultTargetPlatform;
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:majurun/core/services/push_notification_service.dart';
import 'package:majurun/core/services/streak_service.dart';
import 'package:majurun/core/services/user_stats_service.dart';

class HealthSyncResult {
  final int imported;
  final int skipped;
  final String? error;

  HealthSyncResult({required this.imported, required this.skipped, this.error});
}

class HealthSyncService {
  // iOS: AppDelegate's HealthBackgroundObserver sets this SharedPreferences key
  // (native "flutter.health_bg_pending_ms") after showing a "Run synced"
  // notification for a workout saved to Apple Health while the app was closed.
  static const String _bgPendingKey = 'health_bg_pending_ms';
  static const MethodChannel _bgChannel = MethodChannel('com.majurun.app/health_bg');

  /// Bumped (to a timestamp) after a run announced by that notification has
  /// been imported, so the UI can offer to open it.
  static final ValueNotifier<int> backgroundRunImported = ValueNotifier(0);

  static bool _resumeSyncInFlight = false;

  // Read by the iOS HealthBackgroundObserver (as "flutter.<key>") so it does
  // not announce a watch workout that MajuRun was recording on this phone.
  static const String _nativeRunStartedKey = 'native_run_started_ms';
  static const String _nativeRunEndedKey = 'native_run_ended_ms';

  /// Call when a MajuRun run starts / stops on this phone. Best-effort.
  static Future<void> markNativeRun({required bool started}) async {
    try {
      final prefs = await SharedPreferences.getInstance();
      await prefs.setInt(started ? _nativeRunStartedKey : _nativeRunEndedKey,
          DateTime.now().millisecondsSinceEpoch);
    } catch (_) {}
  }

  /// iOS only: when a new watch run lands while the app is in the
  /// FOREGROUND, the native observer calls "newRun" — import it right away.
  static void listenForBackgroundRuns() {
    if (kIsWeb || defaultTargetPlatform != TargetPlatform.iOS) return;
    _bgChannel.setMethodCallHandler((call) async {
      if (call.method == 'newRun') await HealthSyncService().autoSyncOnResume();
      return null;
    });
  }

  final Health _health;
  final FirebaseFirestore _firestore;
  final FirebaseAuth _auth;

  HealthSyncService({
    Health? health,
    FirebaseFirestore? firestore,
    FirebaseAuth? auth,
  })  : _health = health ?? Health(),
        _firestore = firestore ?? FirebaseFirestore.instance,
        _auth = auth ?? FirebaseAuth.instance;

  final List<HealthDataType> types = [
    HealthDataType.WORKOUT,
    HealthDataType.DISTANCE_WALKING_RUNNING,
    HealthDataType.HEART_RATE,
    HealthDataType.ACTIVE_ENERGY_BURNED,
  ];

  /// Check if health permissions are granted
  Future<bool> hasPermissions() async {
    try {
      return await _health.hasPermissions(types) ?? false;
    } catch (e) {
      debugPrint('Health permission check error: $e');
      return false;
    }
  }

  /// Request health permissions
  Future<bool> requestPermissions() async {
    try {
      final granted = await _health.requestAuthorization(types);
      if (granted) await _markAccessRequested();
      return granted;
    } catch (e) {
      debugPrint('Health permission request error: $e');
      return false;
    }
  }

  // iOS never reveals whether READ access was granted (hasPermissions is
  // always null there), so resume sync used to stop on every iPhone. Once
  // the user has answered the Health sheet, requesting again is silent, so
  // "we already asked" is the right signal to sync in the background.
  static const String _accessRequestedKey = 'health_access_requested_v1';

  Future<void> _markAccessRequested() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      await prefs.setBool(_accessRequestedKey, true);
    } catch (_) {}
  }

  /// True when a background sync can run without showing a permission
  /// sheet. Android: the real permission state. iOS: the user has already
  /// been asked (this build, or the first-install import of older builds).
  Future<bool> _canSyncSilently(SharedPreferences prefs) async {
    if (!kIsWeb && defaultTargetPlatform == TargetPlatform.iOS) {
      return (prefs.getBool(_accessRequestedKey) ?? false) ||
          (prefs.getBool('health_auto_synced_v1') ?? false);
    }
    return hasPermissions();
  }

  /// Sync data with customizable date range
  /// [days] - number of days to fetch (default 90 for 3 months history)
  /// [silent] - prevents error logs/popups from disrupting the UI if not needed
  /// [onProgress] - optional callback: (done, total) — called as each workout is processed
  Future<HealthSyncResult> syncData({
    int days = 90,
    bool silent = false,
    void Function(int done, int total)? onProgress,
  }) async {
    final user = _auth.currentUser;
    if (user == null) {
      return HealthSyncResult(imported: 0, skipped: 0, error: 'Not logged in');
    }

    int imported = 0;
    int skipped = 0;

    try {
      // 1. Check permissions — only prompt if not already granted.
      // Calling requestAuthorization() on every sync can trigger the system
      // permission sheet unexpectedly even after the user already approved.
      bool hasPerms = await _health.hasPermissions(types) ?? false;
      if (!hasPerms) {
        hasPerms = await _health.requestAuthorization(types);
        if (hasPerms) await _markAccessRequested();
      }
      if (!hasPerms) {
        if (!silent) debugPrint('Health permissions denied by user.');
        return HealthSyncResult(imported: 0, skipped: 0, error: 'Permissions denied');
      }

      // 2. Fetch data from the specified range
      DateTime now = DateTime.now();
      DateTime fetchStart = now.subtract(Duration(days: days));

      List<HealthDataPoint> healthData = await _health.getHealthDataFromTypes(
        types: types,
        startTime: fetchStart,
        endTime: now,
      );

      // 3. Group data by workout session
      final workouts = <String, Map<String, dynamic>>{};

      for (var point in healthData) {
        if (point.type == HealthDataType.WORKOUT) {
          final workoutId = point.dateFrom.millisecondsSinceEpoch.toString();

          // Extract workout data
          double distance = 0;
          double calories = 0;
          int durationSeconds = 0;
          String workoutType = 'run';
          String sourceName = point.sourceName.isNotEmpty ? point.sourceName : 'Health App';

          if (point.value is WorkoutHealthValue) {
            final workout = point.value as WorkoutHealthValue;
            distance = workout.totalDistance?.toDouble() ?? 0;
            calories = workout.totalEnergyBurned?.toDouble() ?? 0;
            workoutType = workout.workoutActivityType.name.toLowerCase();
          }

          durationSeconds = point.dateTo.difference(point.dateFrom).inSeconds;

          // Only import running/walking workouts
          if (!_isRunningWorkout(workoutType)) continue;

          workouts[workoutId] = {
            'dateFrom': point.dateFrom,
            'dateTo': point.dateTo,
            'distance': distance,
            'calories': calories,
            'durationSeconds': durationSeconds,
            'source': sourceName,
            'workoutType': workoutType,
          };
        }
      }

      // 4. Save workouts to Firebase (with progress reporting)
      final total = workouts.length;
      int done = 0;
      bool importedRunToday = false;
      for (final entry in workouts.entries) {
        final result = await _saveToFirebase(user.uid, entry.key, entry.value);
        if (result) {
          imported++;
          final type = entry.value['workoutType'] as String;
          final end = entry.value['dateTo'] as DateTime;
          final now = DateTime.now();
          if ((type.contains('run') || type.contains('treadmill')) &&
              end.year == now.year && end.month == now.month && end.day == now.day) {
            importedRunToday = true;
          }
        } else {
          skipped++;
        }
        done++;
        onProgress?.call(done, total);
      }

      // A watch/Health run today counts as "ran today": silence tonight's
      // "haven't run today" + "Streak at Risk" alarms. Best-effort.
      if (importedRunToday) {
        try {
          await PushNotificationService().cancelNoRunReminder();
        } catch (e) {
          debugPrint('⚠️ cancelNoRunReminder after import failed: $e');
        }
        // Count it toward the streak like a phone run. Same-day is a no-op in
        // updateStreak, so phone + watch on one day still adds 1. Never throws.
        await StreakService().updateStreak(user.uid);
      }

      debugPrint('✅ Health Sync Complete: $imported imported, $skipped skipped');
      return HealthSyncResult(imported: imported, skipped: skipped);

    } catch (e) {
      if (!silent) debugPrint('Health Sync Error: $e');
      return HealthSyncResult(imported: imported, skipped: skipped, error: e.toString());
    }
  }

  /// Runs only: RUNNING and RUNNING_TREADMILL. Walks, hikes and walking
  /// treadmill sessions are not imported (they inflated run totals).
  static bool _isRunningWorkout(String type) =>
      type.toLowerCase().startsWith('running');

  Future<bool> _saveToFirebase(String uid, String workoutId, Map<String, dynamic> data) async {
    // Skip runs that originated from MajuRun itself (synced to Health Connect and back)
    final sourceName = data['source'] as String;
    final lowerSource = sourceName.toLowerCase();
    if (lowerSource.contains('majurun') || lowerSource.contains('com.majurun')) {
      return false;
    }

    final docRef = _firestore
        .collection('users')
        .doc(uid)
        .collection('training_history')
        .doc('ext_$workoutId');

    // Check if already exists to avoid duplicates
    final existing = await docRef.get();
    if (existing.exists) {
      return false; // Already imported
    }

    // Skip if a native (non-external) MajuRun run already covers this workout
    final workoutStart = data['dateFrom'] as DateTime;
    final workoutEnd = data['dateTo'] as DateTime;
    final distanceM = data['distance'] as double;
    if (await _nativeRunExistsAt(uid, workoutStart, workoutEnd, distanceM / 1000)) {
      debugPrint('⏭️ Skipping duplicate: native run exists near ${workoutStart.toIso8601String()}');
      return false;
    }

    final distance = data['distance'] as double;
    final distanceKm = distance / 1000;
    final durationSeconds = data['durationSeconds'] as int;
    final calories = (data['calories'] as double).round();

    // Calculate pace (min/km)
    String pace = '0:00';
    if (distanceKm > 0 && durationSeconds > 0) {
      final paceSeconds = durationSeconds / distanceKm;
      final paceMin = paceSeconds ~/ 60;
      final paceSec = (paceSeconds % 60).round();
      pace = '$paceMin:${paceSec.toString().padLeft(2, '0')}';
    }

    final planTitle = _getSourceTitle(sourceName);

    await docRef.set({
      'planTitle': planTitle,
      'distanceKm': double.parse(distanceKm.toStringAsFixed(2)),
      'durationSeconds': durationSeconds,
      'pace': pace,
      'calories': calories,
      'completedAt': Timestamp.fromDate(data['dateFrom'] as DateTime),
      'source': sourceName,
      'isExternal': true,
      'shared': false,        // not yet posted to the social feed
      'sharePrompted': false,  // user not yet asked to share
      'syncDate': FieldValue.serverTimestamp(),
    });

    return true;
  }

  /// Returns true if a native (MajuRun-recorded) run with a distance within
  /// 15% of [distanceKm] was saved during the workout window.
  /// Prevents the same run appearing twice when it was recorded on the phone
  /// AND the watch (or Health Connect echoes it back).
  ///
  /// Native runs store completedAt = when the run was SAVED (≈ its end), while
  /// imports store the workout START — so the window spans start−10 min to
  /// end+30 min. (It used to be start±10 min, which missed any shared run
  /// longer than ~10 min.) Strictly wider than before, so it never misses a
  /// duplicate the old check caught.
  Future<bool> _nativeRunExistsAt(
      String uid, DateTime workoutStart, DateTime workoutEnd, double distanceKm) async {
    final windowStart = Timestamp.fromDate(workoutStart.subtract(const Duration(minutes: 10)));
    final windowEnd   = Timestamp.fromDate(workoutEnd.add(const Duration(minutes: 30)));

    final snapshot = await _firestore
        .collection('users').doc(uid)
        .collection('training_history')
        .where('completedAt', isGreaterThanOrEqualTo: windowStart)
        .where('completedAt', isLessThanOrEqualTo: windowEnd)
        .limit(10)
        .get();

    for (final doc in snapshot.docs) {
      final d = doc.data();
      if (d['isExternal'] == true) continue; // ignore other imported runs
      final native = (d['distanceKm'] as num?)?.toDouble() ?? 0;
      if (native > 0 && distanceKm > 0) {
        final diff = (native - distanceKm).abs() / distanceKm;
        if (diff <= 0.15) return true;
      }
      // Also match on time overlap (catches GPS gaps > 15%).
      final span = _nativeSpan(d);
      if (span != null &&
          _isSameRun(span.$1, span.$2, native, workoutStart, workoutEnd, distanceKm)) {
        return true;
      }
    }
    return false;
  }

  /// Two runs by the same person that overlap in time are the same run.
  /// Strict on purpose: the overlap must cover at least half of the LONGER
  /// run (so a 50-second accidental start can't match a 1-hour watch run),
  /// and both distances must be > 0 and within 35% of each other.
  static bool _isSameRun(DateTime aStart, DateTime aEnd, double aKm,
      DateTime bStart, DateTime bEnd, double bKm) {
    if (aKm <= 0 || bKm <= 0) return false;
    if ((aKm - bKm).abs() / max(aKm, bKm) > 0.35) return false;
    final overlapStart = aStart.isAfter(bStart) ? aStart : bStart;
    final overlapEnd = aEnd.isBefore(bEnd) ? aEnd : bEnd;
    final overlap = overlapEnd.difference(overlapStart).inSeconds;
    final longer = max(aEnd.difference(aStart).inSeconds,
        bEnd.difference(bStart).inSeconds);
    return longer > 0 && overlap * 2 >= longer;
  }

  /// A MajuRun run has no stored start: completedAt is when it was SAVED
  /// (≈ its end) and durationSeconds excludes pauses. Estimate the span as
  /// completedAt − duration … completedAt. Pauses or a late save shift the
  /// estimate so it overlaps LESS — the rule can miss, never wrongly match.
  static (DateTime, DateTime)? _nativeSpan(Map<String, dynamic> d) {
    final end = (d['completedAt'] as Timestamp?)?.toDate();
    final secs = (d['durationSeconds'] as num?)?.toInt() ?? 0;
    if (end == null || secs <= 0) return null;
    return (end.subtract(Duration(seconds: secs)), end);
  }

  /// Imported runs store completedAt = the workout START.
  static (DateTime, DateTime)? _importSpan(Map<String, dynamic> d) {
    final start = (d['completedAt'] as Timestamp?)?.toDate();
    final secs = (d['durationSeconds'] as num?)?.toInt() ?? 0;
    if (start == null || secs <= 0) return null;
    return (start, start.add(Duration(seconds: secs)));
  }

  static const String _duplicateCleanupKey = 'health_duplicate_cleanup_v1';
  static const String _nonRunCleanupKey = 'health_non_run_cleanup_v1';

  /// Deletes imports of walks/hikes made before imports became runs-only.
  /// Old imports don't record the workout type, so it's read back from
  /// Apple Health / Health Connect: an import's id is `ext_<workout start
  /// ms>`, so each non-running workout maps to exactly one doc. Only
  /// unshared `ext_` imports are deleted; the workouts stay in Health.
  /// Reading never shows a permission prompt. Throws on failure so the
  /// caller can retry later. Returns the number removed.
  Future<int> removeImportedNonRuns({required int days}) async {
    final uid = _auth.currentUser?.uid;
    if (uid == null) return 0;
    final now = DateTime.now();
    final points = await _health.getHealthDataFromTypes(
      types: [HealthDataType.WORKOUT],
      startTime: now.subtract(Duration(days: days)),
      endTime: now,
    );
    final history = _firestore.collection('users').doc(uid).collection('training_history');
    var removed = 0;
    for (final point in points) {
      final value = point.value;
      if (value is! WorkoutHealthValue) continue;
      if (_isRunningWorkout(value.workoutActivityType.name)) continue;
      final ref = history.doc('ext_${point.dateFrom.millisecondsSinceEpoch}');
      final data = (await ref.get()).data();
      if (data == null || data['isExternal'] != true || data['shared'] == true) continue;
      await ref.delete();
      removed++;
    }
    if (removed > 0) await UserStatsService().recalculateAndSyncStats(uid);
    debugPrint('🧹 Removed $removed imported non-run workout(s)');
    return removed;
  }

  /// Deletes imported Apple Health / Health Connect copies (`ext_` docs) of
  /// runs that were ALSO recorded in MajuRun (pre-263 imports only checked
  /// ±10 min of the workout start, so shared runs were imported twice).
  ///
  /// Only `ext_` imports are ever deleted — a MajuRun-recorded run, a Strava
  /// import, or an import already shared to the feed is never touched. The
  /// source workout stays in Apple Health, so nothing is lost. Recalculates
  /// the profile totals if anything was removed. Returns the number removed.
  Future<int> removeImportedDuplicates({required int days}) async {
    final uid = _auth.currentUser?.uid;
    if (uid == null) return 0;
    final since = DateTime.now().subtract(Duration(days: days));
    final snapshot = await _firestore
        .collection('users').doc(uid)
        .collection('training_history')
        .where('completedAt', isGreaterThanOrEqualTo: Timestamp.fromDate(since))
        .get();

    final natives = <(DateTime, DateTime, double)>[];
    final imports = <QueryDocumentSnapshot<Map<String, dynamic>>>[];
    for (final doc in snapshot.docs) {
      final d = doc.data();
      if (d['isExternal'] == true) {
        if (doc.id.startsWith('ext_') && d['shared'] != true) imports.add(doc);
      } else {
        final span = _nativeSpan(d);
        if (span != null) {
          natives.add((span.$1, span.$2, (d['distanceKm'] as num?)?.toDouble() ?? 0));
        }
      }
    }

    var removed = 0;
    for (final doc in imports) {
      final d = doc.data();
      final span = _importSpan(d);
      if (span == null) continue;
      final km = (d['distanceKm'] as num?)?.toDouble() ?? 0;
      if (natives.any((n) => _isSameRun(n.$1, n.$2, n.$3, span.$1, span.$2, km))) {
        await doc.reference.delete();
        removed++;
      }
    }
    if (removed > 0) await UserStatsService().recalculateAndSyncStats(uid);
    debugPrint('🧹 Removed $removed imported duplicate run(s) from the last $days days');
    return removed;
  }

  String _getSourceTitle(String sourceName) {
    final lowerSource = sourceName.toLowerCase();
    if (lowerSource.contains('strava')) return 'Strava Run';
    if (lowerSource.contains('nike')) return 'Nike Run Club';
    if (lowerSource.contains('adidas') || lowerSource.contains('runtastic')) return 'Adidas Running';
    if (lowerSource.contains('garmin')) return 'Garmin Run';
    if (lowerSource.contains('fitbit')) return 'Fitbit Run';
    if (lowerSource.contains('samsung')) return 'Samsung Health Run';
    if (lowerSource.contains('google')) return 'Google Fit Run';
    if (lowerSource.contains('apple') || lowerSource.contains('health')) return 'Apple Health Run';
    if (lowerSource.contains('runtrainer') || lowerSource.contains('run trainer') ||
        lowerSource.contains('asics') || lowerSource.contains('runkeeper')) {
      return 'Run Trainer';
    }
    if (lowerSource.contains('polar')) return 'Polar Run';
    if (lowerSource.contains('suunto')) return 'Suunto Run';
    if (lowerSource.contains('wahoo')) return 'Wahoo Run';
    if (lowerSource.contains('map my') || lowerSource.contains('mapmyrun')) return 'MapMyRun';
    return 'Imported Run';
  }

  /// Auto-sync on first install — checks SharedPreferences flag so it only
  /// runs once. Intended to be called silently after the user first logs in.
  /// Shows a foreground progress notification so users know the app isn't frozen.
  Future<void> autoSyncOnFirstInstall() async {
    const key = 'health_auto_synced_v1';
    const promptedKey = 'health_first_prompt_shown_v1';
    final prefs = await SharedPreferences.getInstance();
    if (prefs.getBool(key) ?? false) return;
    // Ask once. If declined, don't re-ask on every History visit — the
    // "Import from apps" button is still there.
    if (prefs.getBool(promptedKey) ?? false) return;
    await prefs.setBool(promptedKey, true);

    final granted = await requestPermissions();
    if (!granted) return;

    final pns = PushNotificationService();

    // Show an initial progress notification so the user knows something is happening
    await pns.showSyncProgressNotification(done: 0, total: 0);

    final result = await syncData(
      days: 365,
      silent: true,
      onProgress: (done, total) {
        // Update notification every 10 items to avoid spamming
        if (done % 10 == 0 || done == total) {
          pns.showSyncProgressNotification(done: done, total: total);
        }
      },
    );

    await pns.showSyncCompleteNotification(
      imported: result.imported,
      skipped: result.skipped,
    );

    await prefs.setBool(key, true);
    debugPrint('✅ Auto health sync on first install complete — imported: ${result.imported}');
  }

  /// Auto-sync on app resume. Debounced to once every 30 minutes so it never
  /// runs on every quick foreground. Silent, short 7-day window so it's fast.
  /// Only syncs if health permission is already granted — never prompts here.
  /// Returns the number of newly imported runs.
  Future<int> autoSyncOnResume() async {
    // Resume and the native "newRun" call can overlap — never run two syncs
    // at once (both would pass the duplicate check and import the run twice).
    if (_resumeSyncInFlight) return 0;
    _resumeSyncInFlight = true;
    try {
      if (_auth.currentUser == null) return 0;

      final prefs = await SharedPreferences.getInstance();

      // A "Run synced" notification was shown for a new Apple Health run —
      // import now instead of waiting out the debounce. The native side
      // writes the key, so drop the Dart-side cache first.
      var bgPendingMs = 0;
      if (!kIsWeb && defaultTargetPlatform == TargetPlatform.iOS) {
        await prefs.reload();
        bgPendingMs = prefs.getInt(_bgPendingKey) ?? 0;
      }

      // One-time: remove imported copies of runs also recorded in MajuRun.
      // The flag is set only after success, so a failure retries next resume.
      if (prefs.getBool(_duplicateCleanupKey) != true) {
        await removeImportedDuplicates(days: 400);
        await prefs.setBool(_duplicateCleanupKey, true);
      }

      // One-time: remove walks/hikes imported before imports became
      // runs-only. Failure (no Health access yet) just retries next resume.
      if (prefs.getBool(_nonRunCleanupKey) != true) {
        try {
          await removeImportedNonRuns(days: 400);
          await prefs.setBool(_nonRunCleanupKey, true);
        } catch (e) {
          debugPrint('⚠️ non-run cleanup skipped: $e');
        }
      }

      // Debounce: skip if we synced within the last 30 minutes.
      const tsKey = 'health_last_resume_sync_ms';
      final lastMs = prefs.getInt(tsKey) ?? 0;
      final nowMs = DateTime.now().millisecondsSinceEpoch;
      if (bgPendingMs == 0 && nowMs - lastMs < 30 * 60 * 1000) return 0;

      // Only sync if permission already granted — do not prompt on resume.
      if (!await _canSyncSilently(prefs)) return 0;

      final result = await syncData(days: 7, silent: true);
      await prefs.setInt(tsKey, nowMs);
      // A watch run imported BEFORE the phone run was saved slips past the
      // import check — catch it here on the next sync.
      await removeImportedDuplicates(days: 8);
      if (bgPendingMs != 0) {
        await prefs.remove(_bgPendingKey);
        if (result.imported > 0) {
          backgroundRunImported.value = DateTime.now().millisecondsSinceEpoch;
        }
      }
      debugPrint('🔄 Resume health sync — imported: ${result.imported}');
      return result.imported;
    } catch (e) {
      debugPrint('⚠️ autoSyncOnResume error: $e');
      return 0;
    } finally {
      _resumeSyncInFlight = false;
    }
  }

  /// Returns the most recent imported run that hasn't been shared or had its
  /// share-prompt dismissed yet. Used to show the "share this run?" feed banner.
  /// Returns null if there's nothing to prompt.
  Future<Map<String, dynamic>?> getUnsharedImportedRun() async {
    final uid = _auth.currentUser?.uid;
    if (uid == null) return null;
    try {
      // Single orderBy (auto-indexed) then filter in memory — avoids needing
      // a composite Firestore index for the two equality filters.
      final snap = await _firestore
          .collection('users').doc(uid)
          .collection('training_history')
          .orderBy('completedAt', descending: true)
          .limit(15)
          .get();
      for (final doc in snap.docs) {
        final data = doc.data();
        if (data['isExternal'] != true) continue;
        if (data['sharePrompted'] == true) continue;
        final completedAt = (data['completedAt'] as Timestamp?)?.toDate();
        if (completedAt == null ||
            DateTime.now().difference(completedAt).inDays > 7) {
          continue;
        }
        return {...data, 'id': doc.id};
      }
      return null;
    } catch (e) {
      debugPrint('⚠️ getUnsharedImportedRun error: $e');
      return null;
    }
  }

  /// Post an imported run to the social feed (no map — time/distance/pace only)
  /// and mark it shared. [run] is a doc from getUnsharedImportedRun().
  Future<void> shareImportedRunToFeed(Map<String, dynamic> run) async {
    final user = _auth.currentUser;
    if (user == null) return;
    final docId = run['id'] as String;

    final distanceKm = (run['distanceKm'] as num?)?.toDouble() ?? 0;
    final durationSeconds = (run['durationSeconds'] as num?)?.toInt() ?? 0;
    final pace = run['pace'] as String? ?? '0:00';
    final calories = (run['calories'] as num?)?.toInt() ?? 0;
    final source = run['source'] as String? ?? 'Health App';

    String username = user.displayName ?? 'Runner';
    try {
      final userDoc = await _firestore.collection('users').doc(user.uid).get();
      username = (userDoc.data()?['displayName'] as String?) ?? username;
    } catch (_) {}

    await _firestore.collection('posts').add({
      'userId': user.uid,
      'username': username,
      'content': '🏃 Completed a ${distanceKm.toStringAsFixed(2)}km run! (via $source)',
      'createdAt': FieldValue.serverTimestamp(),
      'planTitle': run['planTitle'] ?? 'Imported Run',
      'distance': distanceKm,
      'pace': pace,
      'durationSeconds': durationSeconds,
      'calories': calories,
      'routePoints': [],     // no GPS map for imported runs
      'likes': [],
      'type': 'run_activity',
      'isExternal': true,
    });

    await _firestore
        .collection('users').doc(user.uid)
        .collection('training_history').doc(docId)
        .update({'shared': true, 'sharePrompted': true});
  }

  /// Mark an imported run's share prompt as dismissed (don't ask again).
  Future<void> dismissImportPrompt(String docId) async {
    final uid = _auth.currentUser?.uid;
    if (uid == null) return;
    try {
      await _firestore
          .collection('users').doc(uid)
          .collection('training_history').doc(docId)
          .update({'sharePrompted': true});
    } catch (e) {
      debugPrint('⚠️ dismissImportPrompt error: $e');
    }
  }

  /// Get the last sync date
  Future<DateTime?> getLastSyncDate() async {
    final uid = _auth.currentUser?.uid;
    if (uid == null) return null;

    final snapshot = await _firestore
        .collection('users')
        .doc(uid)
        .collection('training_history')
        .where('isExternal', isEqualTo: true)
        .orderBy('syncDate', descending: true)
        .limit(1)
        .get();

    if (snapshot.docs.isEmpty) return null;

    final syncDate = snapshot.docs.first.data()['syncDate'];
    if (syncDate is Timestamp) return syncDate.toDate();
    return null;
  }
}