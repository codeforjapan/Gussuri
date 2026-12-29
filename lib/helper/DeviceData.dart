import 'dart:io';
import 'package:device_info_plus/device_info_plus.dart';
import 'package:firebase_core/firebase_core.dart';
import 'package:firebase_crashlytics/firebase_crashlytics.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:uuid/uuid.dart';

class DeviceData {
  DeviceData._() {
    throw AssertionError("private Constructor");
  }

  // resetOnError: v10 で既定が true になった。true だと Android で読み込みや
  // 初期化に失敗したとき保存データを消し（読み込みならその項目、初期化なら
  // 全部）、null や "Data has been reset" という文字列を値として返すことが
  // ある。それを ID と取り違えないよう、失敗は例外にしてデータを残す。
  // migrateWithBackup: v9 の暗号方式からの移行を、途中で落ちてもやり直せる
  // ようにする。その代わり、v10 で新しく入れた端末には暗号方式の印が書かれず、
  // 起動のたびに移行が要るかを試しに読んで確かめる。この確かめが失敗すると
  // 移行が誤って走り、値が消えたり化けたりするので、下の控えで守る。
  static const _defaultStorage = FlutterSecureStorage(
    aOptions: AndroidOptions(resetOnError: false, migrateWithBackup: true),
  );
  static FlutterSecureStorage _storage = _defaultStorage;
  static const _key = 'device_unique_id';

  // ID の控え。secure storage が空になったり、読めなかったり、控えと違う
  // 値を返したりしたときは、新しい ID を作らずにこれを使う。Android では
  // ライブラリが移行を誤って走らせると、データが消えたり別の値に化けたり
  // することがある。
  static const _backupKey = 'device_unique_id_backup';
  // 控えと食い違ったときに secure storage から外した値。念のため残しておく
  static const _displacedKey = 'device_unique_id_displaced';

  // 起動した時点でオンボーディングを済ませていたか。main.dart が設定する。
  // 新規インストールでは ID を初めて読むのがオンボーディングの後なので、
  // そのときの prefs の値ではなく、起動時の値を使う
  static bool _ranBefore = false;
  static void setRanBefore(bool value) => _ranBefore = value;

  // 同時呼び出しのレース条件を防ぐためFutureをキャッシュ
  static Future<String>? _cachedFuture;

  static Future<String> getDeviceUniqueId() {
    // 失敗した Future は残さず、次の呼び出しで読み直す
    return _cachedFuture ??= _resolveId().catchError((Object e, StackTrace st) {
      _cachedFuture = null;
      Error.throwWithStackTrace(e, st);
    });
  }

  static Future<String> _resolveId() async {
    // 控えが使えなくても、secure storage だけで従来どおり動かす
    SharedPreferences? prefs;
    try {
      prefs = await SharedPreferences.getInstance();
    } catch (e, st) {
      _report(e, st, 'shared_preferences unavailable');
    }
    final saved = prefs?.getString(_backupKey);
    final backup = (saved == null || saved.isEmpty) ? null : saved;

    final String? stored;
    try {
      stored = await _storage.read(key: _key);
    } catch (e, st) {
      // 控えがなければ失敗のまま返す（新しい ID は作らない）
      if (backup == null) rethrow;
      _report(e, st, 'secure storage read failed; using backup');
      return backup;
    }

    // 空文字は保存されていないのと同じに扱う
    final hasStored = stored != null && stored.isNotEmpty;
    if (hasStored && stored == backup) return stored;
    if (hasStored && backup == null) {
      await _saveBackup(prefs, stored);
      return stored;
    }

    if (backup != null) {
      // secure storage が空か、控えと食い違う。控えを正として書き戻す。
      // 食い違ったときは、上書きする前の値を別のキーに残す
      if (hasStored) {
        try {
          await prefs!.setString(_displacedKey, stored);
        } catch (e, st) {
          _report(e, st, 'saving displaced device ID failed');
        }
      }
      _report(
        StateError(hasStored ? 'secure value differs from backup' : 'secure value missing'),
        StackTrace.current,
        'restoring device ID from backup',
      );
      try {
        await _storage.write(key: _key, value: backup);
      } catch (e, st) {
        // 書けなくても控えがあるので、次の起動でも同じ ID になる
        _report(e, st, 'secure storage write failed');
      }
      return backup;
    }

    // 初回: iOS は identifierForVendor を引き継ぎ、Android は UUID を作って保存する。
    // secure storage への書き込みが失敗しても ID が残るよう、控えを先に書く
    final id = await _fetchRawDeviceId();
    // オンボーディングを済ませた端末で ID を新しく作るのは、保存していた
    // ID を失ったとき（v9 からの移行でデータが読めなかったときなど）。
    // 防げないが、起きた数を把握できるよう報告する
    if (_ranBefore) {
      _report(StateError('new device ID on an install that has run before'),
          StackTrace.current, 'device ID lost');
    }
    await _saveBackup(prefs, id);
    await _storage.write(key: _key, value: id);
    return id;
  }

  // 控えの書き込みは失敗しても続ける。控えがなくても secure storage に
  // 書ければ ID は残り、次の起動で控えを作り直す
  static Future<void> _saveBackup(SharedPreferences? prefs, String id) async {
    if (prefs == null) return;
    try {
      if (!await prefs.setString(_backupKey, id)) {
        _report(StateError('setString returned false'), StackTrace.current,
            'saving device ID backup failed');
      }
    } catch (e, st) {
      _report(e, st, 'saving device ID backup failed');
    }
  }

  // 控えに頼った場面と失敗を Crashlytics に致命的でないエラーとして送る。
  // ID そのものは送らない。
  static void _report(Object error, StackTrace stack, String reason) {
    try {
      if (Firebase.apps.isEmpty) return;
      FirebaseCrashlytics.instance
          .recordError(error, stack, reason: reason)
          .catchError((Object _) {});
    } catch (_) {
      // 報告の失敗で ID の取得を止めない
    }
  }

  @visibleForTesting
  static void resetForTesting({FlutterSecureStorage? storage}) {
    _cachedFuture = null;
    _ranBefore = false;
    _storage = storage ?? _defaultStorage;
  }

  static Future<String> _fetchRawDeviceId() async {
    if (Platform.isAndroid) {
      // androidInfo.id は Build.ID（ファームウェアラベル）で端末固有値ではないため UUID を使用
      return const Uuid().v4();
    }
    final deviceInfo = DeviceInfoPlugin();
    if (Platform.isIOS) {
      final iosInfo = await deviceInfo.iosInfo;
      // null の場合は 'unknown' でなく UUID を生成（コレクション衝突を防ぐ）
      return iosInfo.identifierForVendor ?? const Uuid().v4();
    } else if (Platform.isLinux) {
      final linuxInfo = await deviceInfo.linuxInfo;
      return linuxInfo.machineId ?? const Uuid().v4();
    } else if (kIsWeb) {
      final webInfo = await deviceInfo.webBrowserInfo;
      return '${webInfo.vendor ?? ''}${webInfo.userAgent ?? ''}${webInfo.hardwareConcurrency}';
    }
    return const Uuid().v4();
  }
}
