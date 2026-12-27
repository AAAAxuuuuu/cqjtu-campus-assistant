import 'dart:convert';

import 'package:core/models/course.dart';
import 'package:core/models/dorm_room.dart';
import 'package:core/models/schedule_calendar_rules.dart';
import 'package:core/utils/polling_utils.dart';
import 'package:core/utils/resource_cache_key.dart';
import 'package:core/utils/schedule_time_utils.dart';
import 'package:data/data.dart';
import 'package:dio/dio.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter_local_notifications/flutter_local_notifications.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:workmanager/workmanager.dart';
import 'app_update_service.dart';
import 'notification_service.dart';
import 'schedule_widget_service.dart';
import 'session_service.dart';

const kBgTaskName = 'balanceMonitor';
const kBgTaskTag = 'com.axu.schedule.balanceMonitor';

const _elecChannelId = 'elec_alert_v2';
const _cardChannelId = 'card_alert_v2';
const _updateChannelId = 'app_update_v1';
const _sessionPrefix = 'session_id_';
const _ticketPrefix = 'login_ticket_';
const _casCookiesPrefix = 'cas_cookies_';
const _jwgCookiesPrefix = 'jwg_cookies_';
const _ecardCookiesPrefix = 'ecard_cookies_';
const _casDomain = 'ids.cqjtu.edu.cn';
const _jwgDomain = 'jwgln.cqjtu.edu.cn';
const _ecardDomain = 'ecard.cqjtu.edu.cn';

class _BgSessionExpiredException implements Exception {}

CampusRuntimeMode resolveBackgroundRuntimeMode(String env) {
  final normalized = env.trim().toLowerCase().replaceAll(RegExp(r'[-_]'), '');
  return switch (normalized) {
    'selfhosted' ||
    'remotebackend' ||
    'backend' =>
      CampusRuntimeMode.selfHosted,
    _ => CampusRuntimeMode.localAndroid,
  };
}

String _redactIdentifier(String value) {
  final trimmed = value.trim();
  if (trimmed.isEmpty) return '<empty>';
  if (trimmed.length <= 4) return 'user_****';
  return 'user_${trimmed.substring(0, 2)}****${trimmed.substring(trimmed.length - 2)}';
}

@pragma('vm:entry-point')
void backgroundCallbackDispatcher() {
  Workmanager().executeTask((taskName, inputData) async {
    if (taskName != kBgTaskName) return true;

    try {
      final now = DateTime.now();
      final prefs0 = await SharedPreferences.getInstance();
      final interval = pollingInterval(now);
      final lastRun = prefs0.getInt('bg_last_run');
      if (!shouldRunPolling(now: now, lastRunAtMs: lastRun)) {
        debugPrint('[BG] throttle skip, interval=$interval');
        return true;
      }

      final plugin = FlutterLocalNotificationsPlugin();
      await plugin.initialize(
        const InitializationSettings(
          android: AndroidInitializationSettings('@mipmap/ic_launcher'),
        ),
      );

      final androidPlugin = plugin.resolvePlatformSpecificImplementation<
          AndroidFlutterLocalNotificationsPlugin>();
      await androidPlugin?.createNotificationChannel(
        const AndroidNotificationChannel(
          _elecChannelId,
          '电费预警',
          description: '电费余额低于阈值时通知',
          importance: Importance.high,
          playSound: true,
          enableVibration: true,
        ),
      );
      await androidPlugin?.createNotificationChannel(
        const AndroidNotificationChannel(
          _cardChannelId,
          '校园卡预警',
          description: '校园卡余额低于阈值时通知',
          importance: Importance.high,
          playSound: true,
          enableVibration: true,
        ),
      );

      await androidPlugin?.createNotificationChannel(
        const AndroidNotificationChannel(
          _updateChannelId,
          '应用更新',
          description: '检测到新版本时提醒下载',
          importance: Importance.high,
          playSound: true,
          enableVibration: true,
        ),
      );

      final prefs = await SharedPreferences.getInstance();
      try {
        await _checkAppUpdate(plugin);
      } catch (e) {
        debugPrint('[BG] app update check failed: $e');
      }

      const storage = FlutterSecureStorage(
        aOptions: AndroidOptions(encryptedSharedPreferences: true),
      );
      final username = await storage.read(key: 'username');
      final password = await storage.read(key: 'password');
      if (username == null ||
          username.trim().isEmpty ||
          password == null ||
          password.trim().isEmpty) {
        debugPrint('[BG] credentials not found, skip');
        return true;
      }
      debugPrint(
        '[BG] credentials loaded username=${_redactIdentifier(username)} passwordLen=${password.length}',
      );

      final elecThreshold = prefs.getDouble('elec_threshold') ?? 10.0;
      final cardThreshold = prefs.getDouble('card_threshold') ?? 20.0;
      final dormParams = _readDormParams(prefs, accountId: username);
      final runtimeMode = resolveBackgroundRuntimeMode(
        const String.fromEnvironment('ENV', defaultValue: 'localAndroid'),
      );

      final sessionService = SessionService();
      final sharedGateway = DirectSchoolCampusGateway(
        sessionStore: sessionService,
        allowSilentPasswordLogin: false,
      );

      var balanceAuthOk = true;
      if (runtimeMode == CampusRuntimeMode.selfHosted) {
        await _runSelfHostedBalanceChecks(
          storage: storage,
          prefs: prefs,
          plugin: plugin,
          username: username,
          password: password,
          elecThreshold: elecThreshold,
          cardThreshold: cardThreshold,
          dormParams: dormParams,
        );
      } else if (runtimeMode == CampusRuntimeMode.localAndroid) {
        balanceAuthOk = await runLocalAndroidBalanceChecks(
          prefs: prefs,
          plugin: plugin,
          username: username,
          password: password,
          elecThreshold: elecThreshold,
          cardThreshold: cardThreshold,
          dormParams: dormParams,
          sessionService: sessionService,
          gateway: sharedGateway,
        );
      }

      // Silent schedule synchronization with 2-hour freshness window and 10/hr rate limiting.
      // NOTE: In localAndroid mode, the headless background Dart isolate has no WebView to solve
      // the Ruishu 6 WAF on jwgln.cqjtu.edu.cn (which returns 412). Therefore, schedule sync is
      // only executed when running in selfHosted mode (or non-localAndroid).
      // Class reminders in localAndroid are kept fresh offline by NotificationService.replenishFromSeedIfNeeded below.
      if (runtimeMode != CampusRuntimeMode.localAndroid &&
          balanceAuthOk &&
          !(await sessionService.isAuthCircuitBroken(username)) &&
          !(await sharedGateway.isAuthCircuitBroken(username))) {
        try {
          await runBackgroundScheduleSync(
            prefs: prefs,
            username: username,
            password: password,
            sessionService: sessionService,
            gateway: sharedGateway,
          );
        } catch (error) {
          debugPrint('[BG] schedule sync unexpected failure: $error');
        }
      } else {
        debugPrint(
          '[BG] skipping headless schedule sync (runtimeMode=$runtimeMode) or circuit breaker for ${_redactIdentifier(username)}',
        );
      }

      // Keep class reminders alive even when the app stays closed: replay
      // the persisted reminder seed when the coverage window is about to end.
      try {
        final replenished = await NotificationService.replenishFromSeedIfNeeded(
          username: username,
        );
        if (replenished) {
          debugPrint('[BG] class reminders replenished from seed');
        }
      } catch (error) {
        debugPrint('[BG] reminder replenish failed: $error');
      }

      await prefs.setInt('bg_last_run', DateTime.now().millisecondsSinceEpoch);
      return true;
    } catch (e) {
      debugPrint('[BG] task failed: ${e.runtimeType}');
      return true;
    }
  });
}

Future<void> _runSelfHostedBalanceChecks({
  required FlutterSecureStorage storage,
  required SharedPreferences prefs,
  required FlutterLocalNotificationsPlugin plugin,
  required String username,
  required String password,
  required double elecThreshold,
  required double cardThreshold,
  required Map<String, String>? dormParams,
}) async {
  final dio = Dio(
    BaseOptions(
      baseUrl: const String.fromEnvironment(
        'BASE_URL',
        defaultValue: 'http://127.0.0.1:8080',
      ),
      connectTimeout: const Duration(seconds: 15),
      receiveTimeout: const Duration(seconds: 30),
    ),
  );

  var sessionId = await _ensureSessionId(storage, dio, username);
  await _restoreLoginState(storage, dio, username, sessionId);

  String? elecBalance;
  String? cardBalance;
  try {
    elecBalance = await _checkSelfHostedElec(
      dio,
      plugin,
      prefs,
      username,
      password,
      sessionId,
      elecThreshold,
      dormParams,
    );
  } on _BgSessionExpiredException {
    sessionId = await _refreshSessionId(storage, dio, username);
    await _restoreLoginState(storage, dio, username, sessionId);
    elecBalance = await _checkSelfHostedElec(
      dio,
      plugin,
      prefs,
      username,
      password,
      sessionId,
      elecThreshold,
      dormParams,
    );
  }

  try {
    cardBalance = await _checkSelfHostedCard(
      dio,
      plugin,
      prefs,
      username,
      password,
      sessionId,
      cardThreshold,
    );
  } on _BgSessionExpiredException {
    sessionId = await _refreshSessionId(storage, dio, username);
    await _restoreLoginState(storage, dio, username, sessionId);
    cardBalance = await _checkSelfHostedCard(
      dio,
      plugin,
      prefs,
      username,
      password,
      sessionId,
      cardThreshold,
    );
  }

  await backfillBalanceCaches(
    prefs: prefs,
    username: username,
    elecBalance: elecBalance,
    cardBalance: cardBalance,
    dormParams: dormParams,
  );
}

@visibleForTesting
Future<bool> runLocalAndroidBalanceChecks({
  required SharedPreferences prefs,
  required FlutterLocalNotificationsPlugin plugin,
  required String username,
  required String password,
  required double elecThreshold,
  required double cardThreshold,
  required Map<String, String>? dormParams,
  SessionService? sessionService,
  DirectSchoolCampusGateway? gateway,
  DateTime? now,
}) async {
  final session = sessionService ?? SessionService();
  final gw = gateway ??
      DirectSchoolCampusGateway(
        sessionStore: session,
        allowSilentPasswordLogin: false,
      );
  String? elecBalance;
  String? cardBalance;
  var authFailed = false;

  // Check circuit breaker first
  if (await session.isAuthCircuitBroken(username) ||
      await gw.isAuthCircuitBroken(username)) {
    debugPrint(
      '[BG] auth circuit breaker active for ${_redactIdentifier(username)}, skipping balance checks',
    );
    return false;
  }

  // Front-gate rate limit check (F5)
  if (!await session.canAttemptAutoLogin(username, now: now)) {
    debugPrint(
      '[BG] auto-login rate limit exceeded for ${_redactIdentifier(username)}, skipping balance checks',
    );
    return false;
  }

  if (dormParams != null) {
    try {
      elecBalance = await gw.getElecBalance(
        username,
        password,
        dormParams: dormParams,
      );
      await _notifyElecIfNeeded(plugin, prefs, elecBalance, elecThreshold);
    } on AuthInvalidFailure catch (e) {
      debugPrint('[BG] local elec check auth invalid: $e');
      authFailed = true;
      await session.markAuthCircuitBroken(username);
    } on CaptchaRequiredFailure catch (e) {
      debugPrint('[BG] local elec check captcha required: $e');
      authFailed = true;
      await session.recordSecurityFailure(username);
    } on CampusFailure catch (e) {
      debugPrint('[BG] local elec check campus failure: $e');
      if (e is! DormNotConfiguredFailure) {
        authFailed = true;
      }
    } catch (error) {
      debugPrint('[BG] local elec check failed: ${error.runtimeType}');
      authFailed = true;
    }
  } else {
    debugPrint('[BG] local elec check skipped: dorm not configured');
  }

  // If previous subtask suffered an auth failure or rate limit, short-circuit!
  if (!authFailed &&
      !(await session.isAuthCircuitBroken(username)) &&
      !(await gw.isAuthCircuitBroken(username))) {
    try {
      cardBalance = await gw.getCampusCardBalance(username, password);
      await _notifyCardIfNeeded(plugin, prefs, cardBalance, cardThreshold);
    } on AuthInvalidFailure catch (e) {
      debugPrint('[BG] local card check auth invalid: $e');
      authFailed = true;
      await session.markAuthCircuitBroken(username);
    } on CaptchaRequiredFailure catch (e) {
      debugPrint('[BG] local card check captcha required: $e');
      authFailed = true;
      await session.recordSecurityFailure(username);
    } on CampusFailure catch (e) {
      debugPrint('[BG] local card check campus failure: $e');
      authFailed = true;
    } catch (error) {
      debugPrint('[BG] local card check failed: ${error.runtimeType}');
      authFailed = true;
    }
  } else {
    debugPrint(
      '[BG] local card check skipped due to previous auth failure or circuit breaker for ${_redactIdentifier(username)}',
    );
  }

  await backfillBalanceCaches(
    prefs: prefs,
    username: username,
    elecBalance: elecBalance,
    cardBalance: cardBalance,
    dormParams: dormParams,
  );

  return !authFailed;
}

Map<String, String>? _readDormParams(
  SharedPreferences prefs, {
  required String accountId,
}) {
  final scopedPrefix = 'user_${accountId.trim()}_';
  final scopedMap = {
    for (final key in DormRoom.preferenceKeys)
      key: prefs.getString('$scopedPrefix$key'),
  };
  final scopedRoom = DormRoom.fromPrefsMap(scopedMap);
  if (scopedRoom != null) return scopedRoom.toQueryParams();

  // Keep background checks working for an installation that has not yet opened
  // the settings page to migrate its legacy, installation-wide dorm selection.
  final legacyMap = {
    for (final key in DormRoom.preferenceKeys) key: prefs.getString(key),
  };
  return DormRoom.fromPrefsMap(legacyMap)?.toQueryParams();
}

Future<String?> _checkSelfHostedElec(
  Dio dio,
  FlutterLocalNotificationsPlugin plugin,
  SharedPreferences prefs,
  String username,
  String password,
  String sessionId,
  double threshold,
  Map<String, String>? dormParams,
) async {
  final queryParams = <String, dynamic>{
    'username': username,
    'password': password,
    'sessionId': sessionId,
    if (dormParams != null) ...dormParams,
  };

  var res = await dio.get('/api/elec/balance', queryParameters: queryParams);
  if (_isSessionExpiredResponse(res.data)) {
    throw _BgSessionExpiredException();
  }
  if (res.data['code'] != 200) {
    debugPrint(
      '[BG] elec first attempt failed code=${res.data['code']} msg=${res.data['msg']}, retry with forceRefresh',
    );
    res = await dio.get(
      '/api/elec/balance',
      queryParameters: {...queryParams, 'forceRefresh': true},
    );
    if (_isSessionExpiredResponse(res.data)) {
      throw _BgSessionExpiredException();
    }
    if (res.data['code'] != 200) {
      debugPrint(
        '[BG] elec retry failed code=${res.data['code']} msg=${res.data['msg']}',
      );
      return null;
    }
  }

  final balStr = res.data['data'] as String? ?? '';
  await _notifyElecIfNeeded(plugin, prefs, balStr, threshold);
  return balStr;
}

Future<String?> _checkSelfHostedCard(
  Dio dio,
  FlutterLocalNotificationsPlugin plugin,
  SharedPreferences prefs,
  String username,
  String password,
  String sessionId,
  double threshold,
) async {
  var res = await dio.get(
    '/api/elec/cardBalance',
    queryParameters: {
      'username': username,
      'password': password,
      'sessionId': sessionId,
    },
  );
  if (_isSessionExpiredResponse(res.data)) {
    throw _BgSessionExpiredException();
  }
  if (res.data['code'] != 200) {
    debugPrint(
      '[BG] card first attempt failed code=${res.data['code']} msg=${res.data['msg']}, retry with forceRefresh',
    );
    res = await dio.get(
      '/api/elec/cardBalance',
      queryParameters: {
        'username': username,
        'password': password,
        'sessionId': sessionId,
        'forceRefresh': true,
      },
    );
    if (_isSessionExpiredResponse(res.data)) {
      throw _BgSessionExpiredException();
    }
    if (res.data['code'] != 200) {
      debugPrint(
        '[BG] card retry failed code=${res.data['code']} msg=${res.data['msg']}',
      );
      return null;
    }
  }

  final balStr = res.data['data'] as String? ?? '';
  await _notifyCardIfNeeded(plugin, prefs, balStr, threshold);
  return balStr;
}

/// Writes background-fetched balances into the foreground resource caches
/// so the app can show the latest known values on the next restore, and
/// records check timestamps for front/back overlap analysis.
@visibleForTesting
Future<void> backfillBalanceCaches({
  required SharedPreferences prefs,
  required String username,
  required String? elecBalance,
  required String? cardBalance,
  required Map<String, String>? dormParams,
}) async {
  final now = DateTime.now().millisecondsSinceEpoch;

  if (elecBalance != null && dormParams != null) {
    final scope =
        "${dormParams['buildid'] ?? ''}:${dormParams['roomid'] ?? ''}";
    await prefs.setString(
      resourceCacheKey('electricity_balance', username: username, scope: scope),
      jsonEncode({'updatedAtMs': now, 'data': elecBalance}),
    );
    await prefs.setInt('bg_elec_checked_at_ms', now);
  }

  if (cardBalance != null) {
    await prefs.setString(
      resourceCacheKey('campus_card_balance', username: username, scope: null),
      jsonEncode({'updatedAtMs': now, 'data': cardBalance}),
    );
    await prefs.setInt('bg_card_checked_at_ms', now);
  }
}

/// Silently synchronizes timetable schedule in background task.
///
/// Adheres to:
/// - 2-hour freshness window: skips network call if schedule was checked within 2 hours.
/// - Auto-login rate limiting: skips if 2 attempts were made in the past 1 hour (min 15-min interval).
/// - Defensive cache guard: never overwrites existing non-empty cache with empty courses.
/// - Standard ResourceCacheStore persistence in SharedPreferences.
/// - Updates desktop AppWidget and class reminders on successful fresh fetch.
/// - Silently catches all errors (captcha, WAF, session timeout, network) without clearing cache.
@visibleForTesting
Future<bool> runBackgroundScheduleSync({
  required SharedPreferences prefs,
  required String username,
  required String password,
  String? semester,
  DirectSchoolCampusGateway? gateway,
  SessionService? sessionService,
  DateTime? now,
}) async {
  final current = now ?? DateTime.now();
  final session = sessionService ?? SessionService();
  final targetSemester = (semester != null && semester.trim().isNotEmpty)
      ? semester.trim()
      : _resolveTargetSemester(prefs, username, current);
  final cacheKey =
      resourceCacheKey('schedule', username: username, scope: targetSemester);

  // 1. Freshness Check (2-hour window)
  final lastCheckedMs = _getScheduleLastCheckedMs(prefs, username, cacheKey);
  if (lastCheckedMs != null && lastCheckedMs > 0) {
    final lastChecked = DateTime.fromMillisecondsSinceEpoch(lastCheckedMs);
    final age = current.difference(lastChecked);
    if (!age.isNegative && age < const Duration(hours: 2)) {
      debugPrint(
        '[BG] schedule freshness hit (age=${age.inMinutes}m < 2h) for ${_redactIdentifier(username)}, skipping network sync',
      );
      return false;
    }
  }

  // 2. Circuit Breaker & Auto-login Rate Limiting Check (<= 2 attempts per hour, min 15-min interval)
  if (await session.isAuthCircuitBroken(username) ||
      (gateway != null && await gateway.isAuthCircuitBroken(username))) {
    debugPrint(
      '[BG] auth circuit breaker active for ${_redactIdentifier(username)}, skipping schedule sync',
    );
    return false;
  }
  final canLogin = await session.canAttemptAutoLogin(username, now: current);
  if (!canLogin) {
    debugPrint(
      '[BG] auto-login rate limit exceeded (2/hr) for ${_redactIdentifier(username)}, skipping schedule sync',
    );
    return false;
  }

  // 3. Network Fetch via Gateway
  final gw = gateway ??
      DirectSchoolCampusGateway(
        sessionStore: session,
        allowSilentPasswordLogin: false,
      );
  final ({List<Course> courses, String remark}) scheduleResult;
  try {
    scheduleResult = await gw.getSchedule(
      username,
      password,
      semester: targetSemester,
    );
  } on AuthInvalidFailure catch (e) {
    await session.markAuthCircuitBroken(username);
    debugPrint(
      '[BG] silent schedule sync auth invalid for ${_redactIdentifier(username)}: $e',
    );
    return false;
  } on CampusFailure catch (e) {
    debugPrint(
      '[BG] silent schedule sync campus failure for ${_redactIdentifier(username)}: $e',
    );
    return false;
  } catch (error) {
    debugPrint(
      '[BG] silent schedule sync network/unknown failure for ${_redactIdentifier(username)}: ${error.runtimeType}',
    );
    return false;
  }

  // 4. Defensive Cache Check: Do not overwrite non-empty cache with empty courses
  final existingRaw = prefs.getString(cacheKey);
  var hasNonEmptyExistingCache = false;
  if (existingRaw != null && existingRaw.isNotEmpty) {
    try {
      final decoded = jsonDecode(existingRaw);
      if (decoded is Map) {
        final data = decoded['data'];
        if (data is Map) {
          final courses = data['courses'];
          if (courses is List && courses.isNotEmpty) {
            hasNonEmptyExistingCache = true;
          }
        }
      }
    } catch (_) {}
  }

  if (scheduleResult.courses.isEmpty && hasNonEmptyExistingCache) {
    debugPrint(
      '[BG] remote schedule is empty while existing cache has courses for $targetSemester, preserving local cache',
    );
    return false;
  }

  // 5. Cache Write in ResourceCacheStore format
  final customCourses = _resolveCustomCourses(prefs, username, targetSemester);
  final allCourses = [...scheduleResult.courses, ...customCourses];
  final payload = jsonEncode({
    'updatedAtMs': current.millisecondsSinceEpoch,
    'data': {
      'courses': allCourses.map((c) => c.toJson()).toList(),
      'remark': scheduleResult.remark,
    },
  });
  await prefs.setString(cacheKey, payload);
  await prefs.setInt(
    'bg_schedule_last_sync_ms_$username',
    current.millisecondsSinceEpoch,
  );
  await prefs.setInt(
    'bg_schedule_checked_at_ms',
    current.millisecondsSinceEpoch,
  );

  // 6. Update Desktop AppWidget & System Class Reminders
  final semesterStart =
      _resolveSemesterStart(prefs, username, targetSemester, current);
  final totalWeeks = _resolveTotalWeeks(prefs, username, targetSemester);
  final calendarRules = _resolveCalendarRules(prefs, username);

  try {
    await ScheduleWidgetService.updateScheduleWidgets(
      courses: allCourses,
      semesterStart: semesterStart,
      selectedSemester: targetSemester,
      remark: scheduleResult.remark,
      totalWeeks: totalWeeks,
      calendarRules: calendarRules,
    );
  } catch (error) {
    debugPrint('[BG] widget update failed: $error');
  }

  try {
    await NotificationService.scheduleClassReminders(
      allCourses,
      semesterStart,
      totalWeeks: totalWeeks,
      calendarRules: calendarRules,
      accountId: username,
    );
  } catch (error) {
    debugPrint('[BG] reminder update failed: $error');
  }

  return true;
}

String _resolveTargetSemester(
  SharedPreferences prefs,
  String username,
  DateTime now,
) {
  final selected = prefs.getString('user_${username}_selected_semester_str') ??
      prefs.getString('selected_semester_str');
  if (selected != null && selected.trim().isNotEmpty) {
    return selected.trim();
  }
  final startDateStr =
      prefs.getString('user_${username}_semester_start_date') ??
          prefs.getString('semester_start_date');
  if (startDateStr != null) {
    final startDate = DateTime.tryParse(startDateStr);
    if (startDate != null) {
      return calculateSemester(startDate);
    }
  }
  return calculateSemester(now);
}

DateTime _resolveSemesterStart(
  SharedPreferences prefs,
  String username,
  String semesterKey,
  DateTime now,
) {
  final keyStartStr =
      prefs.getString('user_${username}_semester_start_key_$semesterKey') ??
          prefs.getString('semester_start_key_$semesterKey');
  if (keyStartStr != null) {
    final date = DateTime.tryParse(keyStartStr);
    if (date != null) return date;
  }
  final defaultStartStr =
      prefs.getString('user_${username}_semester_start_date') ??
          prefs.getString('semester_start_date');
  if (defaultStartStr != null) {
    final date = DateTime.tryParse(defaultStartStr);
    if (date != null) return date;
  }
  return _calculateFallbackSemesterStart(now, semesterKey);
}

DateTime _calculateFallbackSemesterStart(DateTime now, String semesterKey) {
  final parts = semesterKey.split('-');
  if (parts.length == 3) {
    final startYear = int.tryParse(parts[0]);
    final term = parts[2];
    if (startYear != null) {
      if (term == '1') {
        return DateTime(startYear, 9, 1);
      } else if (term == '2') {
        return DateTime(startYear + 1, 2, 20);
      }
    }
  }
  return DateTime(now.year, now.month, 1);
}

int _resolveTotalWeeks(
  SharedPreferences prefs,
  String username,
  String semesterKey,
) {
  final stored =
      prefs.getInt('user_${username}_semester_total_weeks_$semesterKey') ??
          prefs.getInt('semester_total_weeks_$semesterKey') ??
          prefs.getInt('user_${username}_semester_total_weeks') ??
          prefs.getInt('semester_total_weeks');
  if (stored != null && stored > 0) {
    return stored.clamp(1, 40).toInt();
  }
  return 20;
}

ScheduleCalendarRules _resolveCalendarRules(
  SharedPreferences prefs,
  String username,
) {
  final raw = prefs.getString('user_${username}_schedule_calendar_rules') ??
      prefs.getString('schedule_calendar_rules');
  if (raw != null && raw.isNotEmpty) {
    try {
      final decoded = jsonDecode(raw);
      return ScheduleCalendarRules.fromJson(decoded);
    } catch (_) {}
  }
  return ScheduleCalendarRules.empty;
}

List<Course> _resolveCustomCourses(
  SharedPreferences prefs,
  String username,
  String semesterKey,
) {
  final raw = prefs.getString('user_${username}_custom_courses_$semesterKey') ??
      prefs.getString('custom_courses_$semesterKey');
  if (raw != null && raw.isNotEmpty) {
    try {
      final decoded = jsonDecode(raw);
      if (decoded is List) {
        return decoded
            .whereType<Map>()
            .map((item) => Course.fromJson(Map<String, dynamic>.from(item)))
            .map((course) => course.copyWith(isCustom: true))
            .toList();
      }
    } catch (_) {}
  }
  return const <Course>[];
}

int? _getScheduleLastCheckedMs(
  SharedPreferences prefs,
  String username,
  String cacheKey,
) {
  final bgLastSync = prefs.getInt('bg_schedule_last_sync_ms_$username');
  final cachedRaw = prefs.getString(cacheKey);
  int? cacheUpdatedAt;
  if (cachedRaw != null && cachedRaw.isNotEmpty) {
    try {
      final decoded = jsonDecode(cachedRaw);
      if (decoded is Map && decoded['updatedAtMs'] is int) {
        cacheUpdatedAt = decoded['updatedAtMs'] as int;
      }
    } catch (_) {}
  }
  if (bgLastSync != null && cacheUpdatedAt != null) {
    return bgLastSync > cacheUpdatedAt ? bgLastSync : cacheUpdatedAt;
  }
  return bgLastSync ?? cacheUpdatedAt;
}

Future<void> _notifyElecIfNeeded(
  FlutterLocalNotificationsPlugin plugin,
  SharedPreferences prefs,
  String balanceText,
  double threshold,
) async {
  final bal = _parseBalance(balanceText);
  if (bal.isNaN || threshold <= 0 || bal >= threshold) return;
  if (!_canNotify(prefs, 'elec_last_notif')) return;

  await plugin.show(
    101,
    '电费不足提醒',
    '宿舍剩余电费 ¥$balanceText，已低于 ¥${threshold.toStringAsFixed(0)}，请及时充值。',
    const NotificationDetails(
      android: AndroidNotificationDetails(
        _elecChannelId,
        '电费预警',
        channelDescription: '电费余额低于阈值时通知',
        importance: Importance.high,
        priority: Priority.high,
        playSound: true,
        enableVibration: true,
      ),
    ),
    payload: notificationTargetElectricity,
  );
  await prefs.setInt('elec_last_notif', _nowMs());
}

Future<void> _notifyCardIfNeeded(
  FlutterLocalNotificationsPlugin plugin,
  SharedPreferences prefs,
  String balanceText,
  double threshold,
) async {
  final bal = _parseBalance(balanceText);
  if (bal.isNaN || threshold <= 0 || bal >= threshold) return;
  if (!_canNotify(prefs, 'card_last_notif')) return;

  await plugin.show(
    102,
    '校园卡余额不足',
    '校园卡余额 ¥$balanceText，已低于 ¥${threshold.toStringAsFixed(0)}，请及时充值。',
    const NotificationDetails(
      android: AndroidNotificationDetails(
        _cardChannelId,
        '校园卡预警',
        channelDescription: '校园卡余额低于阈值时通知',
        importance: Importance.high,
        priority: Priority.high,
        playSound: true,
        enableVibration: true,
      ),
    ),
    payload: notificationTargetCampusCard,
  );
  await prefs.setInt('card_last_notif', _nowMs());
}

Future<String> _ensureSessionId(
  FlutterSecureStorage storage,
  Dio dio,
  String username,
) async {
  return _refreshSessionId(storage, dio, username);
}

Future<String> _refreshSessionId(
  FlutterSecureStorage storage,
  Dio dio,
  String username,
) async {
  final sessionId = await _createSession(dio, username);
  await storage.write(key: _sessionKey(username), value: sessionId);
  return sessionId;
}

Future<String> _createSession(Dio dio, String username) async {
  final res = await dio.post(
    '/api/auth/createSession',
    queryParameters: {'username': username},
  );
  if (res.data['code'] != 200) {
    throw Exception(res.data['msg'] ?? 'createSession failed');
  }

  final sessionId = _extractSessionId(res.data);
  if (sessionId == null || sessionId.isEmpty) {
    throw Exception('createSession returned empty sessionId');
  }
  return sessionId;
}

Future<void> _restoreLoginState(
  FlutterSecureStorage storage,
  Dio dio,
  String username,
  String sessionId,
) async {
  final ticket = (await storage.read(key: _ticketKey(username)))?.trim() ?? '';
  if (ticket.isNotEmpty) {
    try {
      await _loginWithTicket(dio, username, ticket, sessionId);
    } catch (error) {
      debugPrint(
        '[BG] ticket restore failed username=${_redactIdentifier(username)} reason=${error.runtimeType}',
      );
    }
  }

  await _injectCookiesFromStorage(
    storage: storage,
    dio: dio,
    username: username,
    sessionId: sessionId,
    storageKey: _casCookiesKey(username),
    domain: _casDomain,
    tag: 'CAS',
  );
  await _injectCookiesFromStorage(
    storage: storage,
    dio: dio,
    username: username,
    sessionId: sessionId,
    storageKey: _jwgCookiesKey(username),
    domain: _jwgDomain,
    tag: 'JWG',
  );
  await _injectCookiesFromStorage(
    storage: storage,
    dio: dio,
    username: username,
    sessionId: sessionId,
    storageKey: _ecardCookiesKey(username),
    domain: _ecardDomain,
    tag: 'ECARD',
  );
}

Future<void> _injectCookiesFromStorage({
  required FlutterSecureStorage storage,
  required Dio dio,
  required String username,
  required String sessionId,
  required String storageKey,
  required String domain,
  required String tag,
}) async {
  final cookies = (await storage.read(key: storageKey))?.trim() ?? '';
  if (cookies.isEmpty) return;
  try {
    await _injectCookies(dio, username, sessionId, domain, cookies);
  } catch (error) {
    debugPrint(
      '[BG] $tag cookie restore failed username=${_redactIdentifier(username)} reason=${error.runtimeType}',
    );
  }
}

Future<void> _loginWithTicket(
  Dio dio,
  String username,
  String ticket,
  String sessionId,
) async {
  final res = await dio.post(
    '/api/auth/loginWithTicket',
    queryParameters: {
      'username': username,
      'ticket': ticket,
      'sessionId': sessionId,
    },
  );
  _ensureSuccessCode(res.data, fallbackMessage: 'loginWithTicket failed');
}

Future<void> _injectCookies(
  Dio dio,
  String username,
  String sessionId,
  String domain,
  String cookies,
) async {
  final res = await dio.post(
    '/api/auth/injectCookies',
    queryParameters: {
      'username': username,
      'sessionId': sessionId,
      'domain': domain,
      'cookies': cookies,
    },
  );
  _ensureSuccessCode(res.data, fallbackMessage: 'injectCookies failed');
}

void _ensureSuccessCode(dynamic data, {required String fallbackMessage}) {
  final code = data is Map ? data['code'] : null;
  if (code == 200) return;
  final msg = (data is Map ? data['msg'] : null)?.toString();
  throw Exception(msg == null || msg.isEmpty ? fallbackMessage : msg);
}

String? _extractSessionId(dynamic data) {
  final direct = data['sessionId'];
  if (direct is String && direct.isNotEmpty) return direct;

  final inner = data['data'];
  if (inner is Map<String, dynamic>) {
    final nested = inner['sessionId'];
    if (nested is String && nested.isNotEmpty) return nested;
  }
  if (inner is Map) {
    final nested = inner['sessionId'];
    if (nested is String && nested.isNotEmpty) return nested;
  }
  return null;
}

bool _isSessionExpiredResponse(dynamic data) {
  final code = data['code'];
  final msg = (data['msg'] ?? '').toString().toLowerCase();
  return code == 403 && msg.contains('sessionid');
}

String _sessionKey(String username) => '$_sessionPrefix$username';
String _ticketKey(String username) => '$_ticketPrefix$username';
String _casCookiesKey(String username) => '$_casCookiesPrefix$username';
String _jwgCookiesKey(String username) => '$_jwgCookiesPrefix$username';
String _ecardCookiesKey(String username) => '$_ecardCookiesPrefix$username';

double _parseBalance(String s) =>
    double.tryParse(s.replaceAll(RegExp(r'[^\-0-9.]'), '')) ?? double.nan;

int _nowMs() => DateTime.now().millisecondsSinceEpoch;

bool _canNotify(SharedPreferences prefs, String key) {
  const cooldown = Duration(hours: 4);
  final last = prefs.getInt(key) ?? 0;
  return _nowMs() - last > cooldown.inMilliseconds;
}

Future<void> _checkAppUpdate(FlutterLocalNotificationsPlugin plugin) async {
  final result = await AppUpdateService.checkForStoredInstalledVersion();
  if (result == null || !result.hasUpdate || result.latest == null) return;

  final latest = result.latest!;
  if (!await AppUpdateService.shouldNotify(latest)) return;

  final body = latest.force
      ? '检测到重要更新 ${latest.label}，打开 App 即可下载'
      : '检测到新版本 ${latest.label}，打开 App 查看并下载';

  await plugin.show(
    103,
    '发现新版本',
    body,
    const NotificationDetails(
      android: AndroidNotificationDetails(
        _updateChannelId,
        '应用更新',
        channelDescription: '检测到新版本时提醒下载',
        importance: Importance.high,
        priority: Priority.high,
        playSound: true,
        enableVibration: true,
      ),
    ),
    payload: 'app_update',
  );

  await AppUpdateService.markNotified(latest);
}
