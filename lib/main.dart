import 'dart:async';
import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:provider/provider.dart';
import 'package:firebase_core/firebase_core.dart';
import 'package:firebase_auth/firebase_auth.dart';
import 'package:cloud_firestore/cloud_firestore.dart';
import 'firebase_options.dart';
import 'package:firebase_app_check/firebase_app_check.dart';

// Core services - Use ServiceLocator for singleton access
import 'core/services/analytics_service.dart';
import 'core/services/crash_reporting_service.dart';
import 'core/services/service_locator.dart';
import 'core/services/sentry_service.dart';
import 'core/config/app_config.dart';

// Theme
import 'core/theme/app_theme.dart';
// Repos
import 'modules/auth/domain/repositories/auth_repository.dart';
import 'modules/auth/data/repositories/firebase_auth_impl.dart';
// Training
import 'modules/training/services/training_service.dart';
// Run module - RunController now manages its own dependencies
import 'modules/run/controllers/run_controller.dart';
// Unit preference
import 'core/services/unit_preference_service.dart';
// Wrapper
import 'modules/auth/presentation/widgets/auth_wrapper.dart';
// Counter initializer
import 'core/utils/user_counters_initializer.dart';
import 'core/services/push_notification_service.dart';
import 'core/services/health_sync_service.dart';
import 'core/services/private_profile_service.dart';
import 'core/services/background_location_service.dart';
import 'modules/engagement/engagement_service.dart';
import 'core/services/remote_logger.dart';
import 'core/services/cache_service.dart';
import 'core/services/offline_sync_service.dart';
import 'core/services/watch_sync_service.dart';
import 'package:flutter_timezone/flutter_timezone.dart';
import 'package:timezone/data/latest.dart' as tz_data;
import 'package:timezone/timezone.dart' as tz;

Future<void> main() async {
  // Wrap entire app initialization with Sentry for comprehensive error tracking
  await SentryService.initializeApp(() async {
    WidgetsFlutterBinding.ensureInitialized();

    // Increase Flutter's image memory cache from 100 MB (default) to 250 MB.
    // With 30-40 feed posts each carrying an avatar + post image, the default
    // fills quickly and starts evicting images — causing loading spinners to
    // reappear when scrolling back up.
    PaintingBinding.instance.imageCache.maximumSizeBytes = 250 * 1024 * 1024;

    // Initialize timezone data so scheduled notifications fire at the correct
    // LOCAL time. Without this, tz.local defaults to UTC which causes reminders
    // to fire at wrong times.
    tz_data.initializeTimeZones();
    try {
      // Use flutter_timezone to get the exact location name (e.g. 'Asia/Kuala_Lumpur')
      // instead of manual offset guessing. This handles DST and regional nuances correctly.
      final String currentTimeZone = await FlutterTimezone.getLocalTimezone();
      tz.setLocalLocation(tz.getLocation(currentTimeZone));
    } catch (_) {
      // Fallback: Use a basic offset guess if the plugin fails
      final offset = DateTime.now().timeZoneOffset.inHours;
      final fallbackName = offset >= 0 ? 'Etc/GMT-$offset' : 'Etc/GMT+${-offset}';
      try {
        tz.setLocalLocation(tz.getLocation(fallbackName));
      } catch (_) {
        tz.setLocalLocation(tz.getLocation('UTC'));
      }
    }

    // Audio session is configured once inside VoiceController._initTts() with
    // the correct gainTransientMayDuck + spokenAudio settings.  Configuring it
    // here a second time would overwrite those settings with wrong values
    // (defaultMode + music contentType) and break TTS ducking.

    // Initialize local cache service for offline mode
    await CacheService().initialize();

    // Initialize Firebase
    try {
      await Firebase.initializeApp(
        options: DefaultFirebaseOptions.currentPlatform,
      );
    } catch (e) {
      if (!e.toString().contains('duplicate-app')) rethrow;
    }

    // Offline persistence — feed and profile load instantly on relaunch.
    // Capped at 100MB to prevent disk bloat on heavy users.
    FirebaseFirestore.instance.settings = const Settings(
      persistenceEnabled: true,
      cacheSizeBytes: 100 * 1024 * 1024,
    );

    // Firebase App Check — activated before runApp so every subsequent Firestore/Functions
    // request carries a valid token. App Attest may take a few seconds on first iOS launch,
    // but that happens during the Flutter engine warm-up and doesn't block the first frame.
    // unawaited intentionally: activation is best-effort; a failure here should not crash startup.
    unawaited(FirebaseAppCheck.instance.activate(
      androidProvider: AppConfig.isProduction
          ? AndroidProvider.playIntegrity
          : AndroidProvider.debug,
      appleProvider: AppConfig.isProduction
          ? AppleProvider.appAttestWithDeviceCheckFallback
          : AppleProvider.debug,
    ));

    // Attach remote logger — WARNING+ logs → Firestore app_logs
    RemoteLogger.attach();

    // Initialize ServiceLocator (handles all core services)
    await serviceLocator.initialize();

    // Initialize watch sync — sets up event channel for standalone Apple Watch
    // runs. Runs recorded on the watch while phone was away are delivered here
    // as soon as the phone reconnects; the service saves them to Firestore.
    WatchSyncService().initialize().ignore();

    // Get service instances from ServiceLocator
    final crashReporting = serviceLocator.crashReportingService;
    final analytics = serviceLocator.analyticsService;

    // Setup global error handling
    crashReporting.setupGlobalErrorHandling();

    // Replace the default red debug banner with a minimal fallback widget.
    // In production users never see a crash dump — they see a friendly message.
    ErrorWidget.builder = (FlutterErrorDetails details) {
      if (kDebugMode) return ErrorWidget(details.exception);
      return _AppErrorFallback(error: details.exception.toString());
    };

    runApp(
      MultiProvider(
        providers: [
          Provider<AuthRepository>(create: (_) => FirebaseAuthImpl()),
          ChangeNotifierProvider<TrainingService>(create: (_) => TrainingService()),
          // RunController now creates and manages all run-related controllers internally
          ChangeNotifierProvider<RunController>(create: (_) => RunController()),
          ChangeNotifierProvider<UnitPreferenceService>(create: (_) => UnitPreferenceService()),
          Provider<AnalyticsService>.value(value: analytics),
          Provider<CrashReportingService>.value(value: crashReporting),
          // Exposes watchRunActive so UI can show a banner when watch is running
          ChangeNotifierProvider<WatchSyncService>.value(value: WatchSyncService()),
        ],
        child: const MyApp(),
      ),
    );
  });
}

final _scaffoldMessengerKey = GlobalKey<ScaffoldMessengerState>();

class MyApp extends StatefulWidget {
  const MyApp({super.key});

  @override
  State<MyApp> createState() => _MyAppState();
}

class _MyAppState extends State<MyApp> with WidgetsBindingObserver {
  StreamSubscription<User?>? _authSubscription;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    _setupAuthListener();
    _setupWatchRunCallback();
  }

  void _setupWatchRunCallback() {
    // Inject the shared StatsController so watch-originated runs refresh the
    // run history UI without needing a full reload.
    WatchSyncService().setStatsController(
      context.read<RunController>().statsController,
    );

    WatchSyncService().onWatchRunReceived = (run) {
      final distStr = run.distanceKm.toStringAsFixed(2);
      final s = run.durationSeconds;
      final h = s ~/ 3600;
      final m = (s % 3600) ~/ 60;
      final sec = s % 60;
      final dur = h > 0
          ? '$h:${m.toString().padLeft(2, '0')}:${sec.toString().padLeft(2, '0')}'
          : '${m.toString().padLeft(2, '0')}:${sec.toString().padLeft(2, '0')}';
      _scaffoldMessengerKey.currentState?.showSnackBar(
        SnackBar(
          content: Text('Watch run saved — $distStr km in $dur'),
          behavior: SnackBarBehavior.floating,
        ),
      );
    };
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    // Track foreground state so the location service never restarts its
    // foreground service from the background (crashes on Android 12+).
    BackgroundLocationService.appInForeground =
        state == AppLifecycleState.resumed;

    // Re-schedule notifications every time the app comes back to foreground.
    // Android cancels AlarmManager alarms on app update or device restart, so
    // rescheduling on resume ensures daily notifications survive both events.
    if (state == AppLifecycleState.resumed) {
      final user = FirebaseAuth.instance.currentUser;
      if (user != null) {
        PushNotificationService().scheduleDefaultNotifications();
        EngagementService.maybeRun(user.uid); // engagement addons — isolated
        // Auto-import any new runs from the health app (debounced, silent).
        HealthSyncService().autoSyncOnResume();
      }
    }
  }

  void _setupAuthListener() {
    // Use singleton instances from ServiceLocator - NOT new instances
    final analytics = serviceLocator.analyticsService;
    final crashReporting = serviceLocator.crashReportingService;
    final sentry = serviceLocator.sentryService;

    // Capture the service reference synchronously — avoids BuildContext across async gap
    final trainingService = context.read<TrainingService>();
    _authSubscription = FirebaseAuth.instance.authStateChanges().listen((user) {
      if (user != null) {
        UserCountersInitializer.initializeOnFirstLaunch();
        // Tag platform + activity so installs/active users can be counted in
        // Firestore directly (backfills existing testers on their next login).
        final platform = kIsWeb
            ? 'web'
            : (defaultTargetPlatform == TargetPlatform.android
                ? 'android'
                : (defaultTargetPlatform == TargetPlatform.iOS ? 'ios' : 'other'));
        FirebaseFirestore.instance.collection('users').doc(user.uid).set({
          'platform': platform,
          'lastActiveAt': FieldValue.serverTimestamp(),
        }, SetOptions(merge: true)).ignore();
        // Restore active training plan progress from Firestore
        trainingService.loadProgress().ignore();
        // Initialize notifications + schedule default daily notifications
        PushNotificationService().initialize().then((_) {
          PushNotificationService().scheduleDefaultNotifications();
          EngagementService.maybeRun(user.uid); // engagement addons — isolated
        });
        // Move email/phone/dob/gender off the public profile (one-time per
        // account; no-op afterwards). Best-effort, never blocks startup.
        PrivateProfileService.migrateFromPublicProfile(user.uid);
        // The first Apple Health / Health Connect import (and its permission
        // sheet) now happens when the user first opens Run History, not on
        // sign-in — a brand-new user shouldn't face the Health sheet before
        // seeing the app. See RunHistoryScreen.initState.
        // Upload any runs saved offline while the device had no connectivity
        OfflineSyncService.start();
        // Set user ID for analytics, crash reporting, and Sentry
        analytics.setUserId(user.uid);
        crashReporting.setUserId(user.uid);
        sentry.setUser(user);
      } else {
        // Clear user ID when logged out
        analytics.setUserId(null);
        crashReporting.clearUserId();
        sentry.clearUser();
        OfflineSyncService.stop();
      }
    });
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    _authSubscription?.cancel();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return MaterialApp(
      title: 'Majurun',
      debugShowCheckedModeBanner: false,
      scaffoldMessengerKey: _scaffoldMessengerKey,
      // Use premium dark theme for professional look
      theme: AppTheme.darkTheme,
      darkTheme: AppTheme.darkTheme,
      themeMode: ThemeMode.dark,
      home: const AuthWrapper(),
    );
  }
}

/// Minimal production error fallback shown instead of the red debug banner.
class _AppErrorFallback extends StatelessWidget {
  const _AppErrorFallback({required this.error});
  final String error;

  @override
  Widget build(BuildContext context) {
    return const Material(
      color: Color(0xFF0D0D0D),
      child: SafeArea(
        child: Center(
          child: Padding(
            padding: EdgeInsets.symmetric(horizontal: 32),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                Icon(Icons.warning_amber_rounded,
                    size: 56, color: Color(0xFF7ED957)),
                SizedBox(height: 20),
                Text(
                  'Something went wrong',
                  textAlign: TextAlign.center,
                  style: TextStyle(
                    fontSize: 20,
                    fontWeight: FontWeight.bold,
                    color: Colors.white,
                  ),
                ),
                SizedBox(height: 8),
                Text(
                  'Your run data is safe. Please restart the app.',
                  textAlign: TextAlign.center,
                  style: TextStyle(fontSize: 14, color: Colors.white54),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}