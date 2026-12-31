import 'dart:async';

import 'package:firebase_crashlytics/firebase_crashlytics.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_local_notifications/flutter_local_notifications.dart';
import 'package:flutter_timezone/flutter_timezone.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:timezone/data/latest_all.dart' as tz;
import 'package:timezone/timezone.dart' as tz;

import '../gen_l10n/app_localizations.dart';

/// The daily reminder to record last night's sleep.
///
/// It is one notification a day at the chosen time. Instead of a repeating
/// notification, one notification per day is scheduled for today and the
/// next [_daysAhead] days, so that today's can be skipped once today's record
/// is saved. (A repeating trigger on iOS matches only the hour and minute, so
/// it can't start tomorrow.) The schedule is renewed on every launch, when the
/// settings change, whenever today's record is saved or found, and on return
/// to the app only if the day, time zone, language, permission or settings
/// have changed, or the last renewal failed.
class Reminder {
  Reminder._();

  static const _enabledKey = 'reminder_enabled';
  static const _hourKey = 'reminder_hour';
  static const _minuteKey = 'reminder_minute';
  static const _doneDayKey = 'reminder_done_day';

  static const defaultHour = 9;
  static const defaultMinute = 0;
  // Today's and the next this many days are scheduled: at most 61, as iOS
  // keeps at most 64 pending notifications per app. The schedule runs out if
  // the app isn't opened for this many days.
  static const _daysAhead = 60;
  static const _channelId = 'daily_reminder';

  static final _plugin = FlutterLocalNotificationsPlugin();
  static bool _initialized = false;
  static AppLifecycleListener? _lifecycle;
  static Future<void> _pending = Future.value();
  // What the current schedule was made from. See reschedule.
  static String? _scheduledFrom;

  /// Increments when a reminder is tapped. The home tab listens to it and
  /// opens the input screen.
  static final openRequests = ValueNotifier<int>(0);
  static bool _pendingOpen = false;

  /// Returns true once per tap, so only one screen acts on it.
  static bool takePendingOpen() {
    final pending = _pendingOpen;
    _pendingOpen = false;
    return pending;
  }

  static void _requestOpen() {
    _pendingOpen = true;
    openRequests.value++;
  }

  static Future<void> init() async {
    if (_initialized) return;
    tz.initializeTimeZones();
    await _updateLocation();
    await _plugin.initialize(
      settings: const InitializationSettings(
        android: AndroidInitializationSettings('ic_notification'),
        // Permission is asked for explicitly in requestPermission().
        iOS: DarwinInitializationSettings(
          requestAlertPermission: false,
          requestBadgePermission: false,
          requestSoundPermission: false,
        ),
      ),
      onDidReceiveNotificationResponse: (_) => _requestOpen(),
    );
    final launch = await _plugin.getNotificationAppLaunchDetails();
    if (launch?.didNotificationLaunchApp ?? false) _pendingOpen = true;
    _lifecycle ??= AppLifecycleListener(
        onResume: () => unawaited(reschedule(onlyIfChanged: true)));
    _initialized = true;
  }

  /// Follows the device's current time zone, which may have changed since
  /// the last call (for example after travel).
  static Future<void> _updateLocation() async {
    try {
      final info = await FlutterTimezone.getLocalTimezone();
      tz.setLocalLocation(tz.getLocation(info.identifier));
    } catch (_) {
      // Unknown zone name: use a zone with the device's current offset.
      // Times stay right until the next daylight saving change.
      tz.setLocalLocation(_locationForOffset(DateTime.now().timeZoneOffset));
    }
  }

  /// A real zone with [offset] now. A real name is needed, since Android
  /// looks the zone up by name.
  static tz.Location _locationForOffset(Duration offset) {
    if (offset.inMinutes % 60 == 0) {
      final h = offset.inHours;
      // Etc/GMT names have the opposite sign: Etc/GMT-9 is UTC+9.
      final name = h == 0 ? 'Etc/UTC' : 'Etc/GMT${h > 0 ? '-' : '+'}${h.abs()}';
      try {
        return tz.getLocation(name);
      } catch (_) {}
    }
    final now = DateTime.now().millisecondsSinceEpoch;
    for (final location in tz.timeZoneDatabase.locations.values) {
      if (location.timeZone(now).offset == offset) return location;
    }
    return tz.UTC;
  }

  static Future<bool> isEnabled() async =>
      (await SharedPreferences.getInstance()).getBool(_enabledKey) ?? false;

  static Future<({int hour, int minute})> time() async {
    final prefs = await SharedPreferences.getInstance();
    return (
      hour: prefs.getInt(_hourKey) ?? defaultHour,
      minute: prefs.getInt(_minuteKey) ?? defaultMinute,
    );
  }

  /// Asks the OS for permission to show notifications. Returns whether they
  /// are allowed.
  static Future<bool> requestPermission() async {
    if (defaultTargetPlatform == TargetPlatform.iOS) {
      return await _plugin
              .resolvePlatformSpecificImplementation<IOSFlutterLocalNotificationsPlugin>()
              ?.requestPermissions(alert: true, sound: true) ??
          false;
    }
    final android = _plugin
        .resolvePlatformSpecificImplementation<AndroidFlutterLocalNotificationsPlugin>();
    return await android?.requestNotificationsPermission() ?? false;
  }

  /// Whether the OS currently allows this app's notifications.
  static Future<bool> isPermitted() async {
    if (defaultTargetPlatform == TargetPlatform.iOS) {
      final options = await _plugin
          .resolvePlatformSpecificImplementation<IOSFlutterLocalNotificationsPlugin>()
          ?.checkPermissions();
      return options?.isEnabled ?? false;
    }
    return await _plugin
            .resolvePlatformSpecificImplementation<AndroidFlutterLocalNotificationsPlugin>()
            ?.areNotificationsEnabled() ??
        false;
  }

  static Future<void> openSettings() async {
    await _plugin.openAppNotificationSettings();
  }

  // The setters don't wait for the reschedule, which may queue behind
  // others; it never throws.
  static Future<void> setEnabled(bool enabled) async {
    await (await SharedPreferences.getInstance()).setBool(_enabledKey, enabled);
    unawaited(reschedule(settingsChanged: true));
  }

  static Future<void> setTime(int hour, int minute) async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.setInt(_hourKey, hour);
    await prefs.setInt(_minuteKey, minute);
    unawaited(reschedule(settingsChanged: true));
  }

  /// Call when the record for [day] (today, when the caller checked) exists,
  /// so that day's reminder doesn't fire. The caller passes the day it
  /// checked, since the date may have changed since. Never throws, so callers
  /// needn't wait for it. Returns the day it marked, or null if that day was
  /// already marked (or marking failed), for [unmarkRecorded].
  static Future<int?> markRecorded(DateTime day) async {
    final id = _dayId(day);
    try {
      final prefs = await SharedPreferences.getInstance();
      if (prefs.getInt(_doneDayKey) == id) return null;
      await prefs.setInt(_doneDayKey, id);
    } catch (e, s) {
      _report(e, s, 'markRecorded');
      return null;
    }
    unawaited(reschedule());
    return id;
  }

  /// Undoes [markRecorded] when saving the record failed, so that day's
  /// reminder comes back. [day] is what markRecorded returned. Never
  /// throws.
  static Future<void> unmarkRecorded(int day) async {
    try {
      final prefs = await SharedPreferences.getInstance();
      if (prefs.getInt(_doneDayKey) != day) return;
      await prefs.remove(_doneDayKey);
    } catch (e, s) {
      _report(e, s, 'unmarkRecorded');
      return;
    }
    await reschedule();
  }

  /// Replaces the reminders with ones for today and the next [_daysAhead]
  /// days, using the current settings, time zone and language. Calls run one
  /// at a time, so that one's cancel can't wipe out another's schedule.
  ///
  /// With [onlyIfChanged], nothing is done unless the day, time zone,
  /// language, permission or settings differ from the last schedule. Returning
  /// to the app happens often (even closing Control Center counts), and
  /// rescheduling is slow on Android. Launching always reschedules: on Android
  /// a force stop deletes the alarms.
  ///
  /// Today's reminder is kept once its time has passed (see _reschedule),
  /// unless [settingsChanged] and it hasn't been shown yet: it would come at
  /// the old time.
  static Future<void> reschedule(
      {bool onlyIfChanged = false, bool settingsChanged = false}) {
    final next =
        _pending.then((_) => _reschedule(onlyIfChanged, settingsChanged));
    _pending = next;
    return next;
  }

  static Future<void> _reschedule(bool onlyIfChanged, bool settingsChanged) async {
    try {
      await _updateLocation();
      final prefs = await SharedPreferences.getInstance();
      final enabled = prefs.getBool(_enabledKey) ?? false;
      final hour = prefs.getInt(_hourKey) ?? defaultHour;
      final minute = prefs.getInt(_minuteKey) ?? defaultMinute;
      final doneDay = prefs.getInt(_doneDayKey);
      final l = _localizations();
      final now = tz.TZDateTime.now(tz.local);
      // iOS drops reminders added while notifications aren't allowed, so
      // permission is part of it too.
      final from = [
        enabled, hour, minute, doneDay, tz.local.name,
        _dayId(now), l.localeName,
        enabled && await isPermitted(),
      ].join('|');
      if (onlyIfChanged && from == _scheduledFrom) return;
      _scheduledFrom = null;

      if (!enabled) {
        await _plugin.cancelAll();
        _scheduledFrom = from;
        return;
      }

      final details = NotificationDetails(
        android: AndroidNotificationDetails(_channelId, l.reminderChannelName),
        iOS: const DarwinNotificationDetails(),
      );
      // The plugin rejects times in the past, so leave a margin.
      final earliest = now.add(const Duration(seconds: 10));
      final days = <int, tz.TZDateTime>{};
      for (var d = 0; d <= _daysAhead; d++) {
        final at = tz.TZDateTime(
            tz.local, now.year, now.month, now.day + d, hour, minute);
        if (!at.isAfter(earliest)) continue;
        final id = _dayId(at);
        if (id != doneDay) days[id] = at;
      }
      // Today's reminder, once its time has passed, can't be scheduled again.
      // Keep it until today is recorded: on Android it may not have arrived
      // yet (inexact), and on iOS it may be waiting unread.
      final todayId = _dayId(now);
      final keep = todayId != doneDay && !days.containsKey(todayId) ? todayId : null;
      await _cancelAllBut(days.keys.toSet(), keep, keepPending: !settingsChanged);

      var reported = false;
      for (final MapEntry(key: id, value: at) in days.entries) {
        // One failure shouldn't leave the remaining days unscheduled.
        try {
          await _plugin.zonedSchedule(
            id: id,
            scheduledDate: at,
            notificationDetails: details,
            // Inexact needs no exact-alarm permission. Android may deliver it
            // late.
            androidScheduleMode: AndroidScheduleMode.inexactAllowWhileIdle,
            title: l.reminderTitle,
            body: l.reminderBody,
          );
        } catch (e, s) {
          // Once per reschedule, since the other days likely fail the same way.
          if (!reported) _report(e, s, 'scheduling $id');
          reported = true;
        }
      }
      // After a failure, the next return to the app tries again.
      if (!reported) _scheduledFrom = from;
    } catch (e, s) {
      _report(e, s, 'reschedule');
    }
  }

  static void _report(Object e, StackTrace s, String what) {
    debugPrint('Reminder: $what failed: $e\n$s');
    try {
      FirebaseCrashlytics.instance.recordError(e, s, reason: 'Reminder $what');
    } catch (_) {
      // Crashlytics isn't set up (as in tests).
    }
  }

  /// Cancels the scheduled and shown reminders except [keep], and except
  /// those in [replaced], which are about to be scheduled again (scheduling an
  /// id replaces it). Without [keepPending], [keep] is kept only if shown.
  static Future<void> _cancelAllBut(Set<int> replaced, int? keep,
      {required bool keepPending}) async {
    if (keep == null) {
      // Also removes reminders already shown, so old ones don't pile up.
      await _plugin.cancelAll();
      return;
    }
    try {
      final pending = {
        for (final r in await _plugin.pendingNotificationRequests()) r.id,
      };
      final shown = {
        for (final n in await _plugin.getActiveNotifications())
          if (n.id != null) n.id!,
      };
      final kept = keepPending || shown.contains(keep) ? {keep} : <int>{};
      for (final id in {...pending, ...shown}.difference({...replaced, ...kept})) {
        await _plugin.cancel(id: id);
      }
    } catch (e, s) {
      _report(e, s, 'cancelling');
      await _plugin.cancelAll();
    }
  }

  /// yyyymmdd, which is unique per day and fits in 32 bits.
  static int _dayId(DateTime t) => t.year * 10000 + t.month * 100 + t.day;

  /// The app's strings for the device language, falling back the same way
  /// MaterialApp does (to the first supported locale).
  static AppLocalizations _localizations() {
    for (final locale in PlatformDispatcher.instance.locales) {
      final match = AppLocalizations.supportedLocales
          .where((l) => l.languageCode == locale.languageCode);
      if (match.isNotEmpty) return lookupAppLocalizations(match.first);
    }
    return lookupAppLocalizations(AppLocalizations.supportedLocales.first);
  }
}
