import 'dart:async';
import 'package:firebase_crashlytics/firebase_crashlytics.dart';
import 'package:flutter/foundation.dart';
import 'package:material_ui/material_ui.dart';
import 'package:flutter_screenutil/flutter_screenutil.dart';
import 'package:firebase_core/firebase_core.dart';
import 'package:gussuri/about_me.dart';
import 'package:gussuri/base.dart';
import 'package:gussuri/helper/DeviceData.dart';
import 'package:gussuri/helper/reminder.dart';
import 'package:gussuri/utils.dart';
import 'package:provider/provider.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'firebase_options.dart';
import 'package:intl/intl_standalone.dart';
import 'gen_l10n/app_localizations.dart';

void main() async {
  WidgetsFlutterBinding.ensureInitialized();
  await findSystemLocale();
  try {
    await Firebase.initializeApp(
      options: DefaultFirebaseOptions.currentPlatform,
    );
  } on FirebaseException catch (e) {
    if (e.code != 'duplicate-app') {
      runApp(MaterialApp(
        home: Scaffold(body: Center(child: SelectableText('Firebase init error:\n$e'))),
      ));
      return;
    }
  } catch (e, s) {
    runApp(MaterialApp(
      home: Scaffold(body: Center(child: SelectableText('Firebase init error:\n$e\n$s'))),
    ));
    return;
  }
  FlutterError.onError = (errorDetails) {
    FirebaseCrashlytics.instance.recordFlutterFatalError(errorDetails);
  };
  PlatformDispatcher.instance.onError = (error, stack) {
    FirebaseCrashlytics.instance.recordError(error, stack, fatal: true);
    return true;
  };
  final prefs = await SharedPreferences.getInstance();
  final hasSeenOnboarding = prefs.getBool('hasSeenOnboarding') ?? false;
  DeviceData.setRanBefore(hasSeenOnboarding);
  try {
    await Reminder.init();
    // After the first frame, so the first screen doesn't wait for it: on
    // Android each of the (up to 61) reminders takes a call to the platform.
    WidgetsBinding.instance.addPostFrameCallback(
        (_) => unawaited(Reminder.reschedule()));
  } catch (e, s) {
    FirebaseCrashlytics.instance.recordError(e, s);
  }
  runApp(
    ChangeNotifierProvider(
      create: (context) => CalenderState(),
      child: Gussuri(showOnboarding: !hasSeenOnboarding),
    ),
  );
}

class Gussuri extends StatelessWidget {
  final bool showOnboarding;
  const Gussuri({super.key, required this.showOnboarding});

  @override
  Widget build(BuildContext context) {
    return ScreenUtilInit(
        designSize: const Size(360, 690),
        builder: (context, child) {
          return MaterialApp(
            title: 'Gussuri',
            localizationsDelegates: AppLocalizations.localizationsDelegates,
            supportedLocales: const [
              ...AppLocalizations.supportedLocales,
              // Our Chinese text (app_zh.arb) is Traditional, written for
              // Taiwan. Listing zh_Hant_TW makes Traditional Chinese devices
              // resolve here, so Material widgets use Taiwan strings instead
              // of Simplified (zh) or Hong Kong (zh_Hant) ones.
              Locale.fromSubtags(languageCode: 'zh', scriptCode: 'Hant', countryCode: 'TW'),
            ],
            debugShowCheckedModeBanner: false,
            theme: ThemeData(useMaterial3: false),
            // table_calendar still uses package:flutter/material.dart, whose
            // Theme and localizations are separate from material_ui's. Without
            // this, its Theme.of falls back to a default theme and its
            // MaterialLocalizations are missing. Remove this, and the legacy
            // Theme and Material in calendar.dart, once table_calendar uses
            // material_ui.
            // ignore: deprecated_member_use
            builder: (context, child) => MaterialUiCompatibilityBridge(child: child!),
            home: showOnboarding ? const AboutMe(isOnboarding: true) : const Base(),
          );
        });
  }
}
