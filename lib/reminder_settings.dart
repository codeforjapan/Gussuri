import 'package:firebase_crashlytics/firebase_crashlytics.dart';
import 'package:material_ui/material_ui.dart';
import 'package:gussuri/component/title_box.dart';
import 'package:gussuri/helper/reminder.dart';
import 'gen_l10n/app_localizations.dart';

/// Turns the morning reminder on or off and sets its time.
class ReminderSettings extends StatefulWidget {
  const ReminderSettings({super.key});

  @override
  State<ReminderSettings> createState() => _ReminderSettingsState();
}

class _ReminderSettingsState extends State<ReminderSettings> with WidgetsBindingObserver {
  bool? _enabled;
  bool _permitted = true;
  bool _busy = false;
  TimeOfDay _time = const TimeOfDay(hour: Reminder.defaultHour, minute: Reminder.defaultMinute);

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    _load();
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    super.dispose();
  }

  // Coming back from the OS settings may have changed the permission.
  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    // Not while the switch is busy: closing the permission dialog counts as
    // a return, and the stale values read here would undo the switch.
    if (state == AppLifecycleState.resumed && !_busy) _load();
  }

  Future<void> _load() async {
    // On failure, show the defaults rather than an empty screen.
    var enabled = false;
    var time = (hour: Reminder.defaultHour, minute: Reminder.defaultMinute);
    var permitted = _permitted;
    try {
      enabled = await Reminder.isEnabled();
      time = await Reminder.time();
      permitted = await Reminder.isPermitted();
    } catch (e, s) {
      FirebaseCrashlytics.instance.recordError(e, s);
    }
    if (!mounted || _busy) return;
    setState(() {
      _enabled = enabled;
      _time = TimeOfDay(hour: time.hour, minute: time.minute);
      _permitted = permitted;
    });
  }

  Future<void> _setEnabled(bool value) async {
    // A second permission request while the first is still open would fail.
    setState(() => _busy = true);
    try {
      var permitted = _permitted;
      if (value && !permitted) permitted = await Reminder.requestPermission();
      await Reminder.setEnabled(value);
      if (!mounted) return;
      setState(() {
        _enabled = value;
        _permitted = permitted;
      });
    } catch (e, s) {
      FirebaseCrashlytics.instance.recordError(e, s);
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<void> _pickTime() async {
    final picked = await showTimePicker(context: context, initialTime: _time);
    // Unchanged: renewing would drop today's reminder if it's still due.
    if (picked == null || picked == _time) return;
    try {
      await Reminder.setTime(picked.hour, picked.minute);
    } catch (e, s) {
      FirebaseCrashlytics.instance.recordError(e, s);
      return;
    }
    if (mounted) setState(() => _time = picked);
  }

  @override
  Widget build(BuildContext context) {
    final l = AppLocalizations.of(context)!;
    final enabled = _enabled;
    return Scaffold(
      body: Column(
        children: [
          TitleBox(text: l.reminder),
          Expanded(
            child: Center(
              child: ConstrainedBox(
                constraints: const BoxConstraints(maxWidth: 600),
                child: enabled == null
                    ? const SizedBox.shrink()
                    : ListView(
                        children: [
                          SwitchListTile(
                            title: Text(l.reminderEnable),
                            value: enabled,
                            onChanged: _busy ? null : _setEnabled,
                          ),
                          ListTile(
                            enabled: enabled,
                            title: Text(l.reminderTime),
                            trailing: Text(
                              _time.format(context),
                              style: const TextStyle(fontSize: 16),
                            ),
                            onTap: _pickTime,
                          ),
                          if (enabled && !_permitted)
                            ListTile(
                              leading: const Icon(Icons.warning_amber, color: Colors.orange),
                              title: Text(l.reminderNotPermitted),
                              trailing: TextButton(
                                onPressed: Reminder.openSettings,
                                child: Text(l.reminderOpenSettings),
                              ),
                            ),
                          Padding(
                            padding: const EdgeInsets.all(16),
                            child: Text(
                              l.reminderNote,
                              style: const TextStyle(fontSize: 13, color: Colors.black54),
                            ),
                          ),
                        ],
                      ),
              ),
            ),
          ),
        ],
      ),
    );
  }
}
