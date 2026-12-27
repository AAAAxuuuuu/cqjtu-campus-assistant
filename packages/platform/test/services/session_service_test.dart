import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:campus_platform/services/credential_service.dart';
import 'package:campus_platform/services/session_service.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUp(() {
    FlutterSecureStorage.setMockInitialValues({});
    SharedPreferences.setMockInitialValues({});
  });

  test('clearing a ticket removes both its value and timestamp', () async {
    final service = SessionService();

    await service.saveTicket('student-a', 'single-use-ticket');
    expect(await service.loadTicket('student-a'), 'single-use-ticket');
    expect(await service.loadTicketUpdatedAt('student-a'), isNotNull);

    await service.clearTicket('student-a');

    expect(await service.loadTicket('student-a'), isNull);
    expect(await service.loadTicketUpdatedAt('student-a'), isNull);
  });

  test(
    'clearing login artifacts keeps no session data for that account',
    () async {
      final service = SessionService();

      await service.saveSessionId('student-a', 'session-a');
      await service.saveTicket('student-a', 'ticket-a');
      await service.saveCasCookies('student-a', 'cas=a');
      await service.saveJwgCookies('student-a', 'jwg=a');
      await service.saveEcardCookies('student-a', 'ecard=a');
      await service.saveZoveToken('student-a', 'token-a');

      await service.clearLoginArtifacts('student-a');

      expect(await service.loadSessionId('student-a'), isNull);
      expect(await service.loadTicket('student-a'), isNull);
      expect(await service.loadCasCookies('student-a'), isNull);
      expect(await service.loadJwgCookies('student-a'), isNull);
      expect(await service.loadEcardCookies('student-a'), isNull);
      expect(await service.loadZoveToken('student-a'), isNull);
      expect(await service.loadAutoLoginAttempts('student-a'), isEmpty);
      expect(await service.loadManualLoginAttempts('student-a'), isEmpty);
      expect(await service.isInSecurityCooldown('student-a'), isFalse);
      expect(await service.loadSportsLoginAttempts('student-a'), isEmpty);
    },
  );

  test(
      'auto-login rate limiter enforces 2 attempts per hour limit and 15-min interval',
      () async {
    final service = SessionService();
    final baseTime = DateTime(2026, 9, 16, 12, 0, 0);

    // Initial state: full quota of 2
    expect(
        await service.canAttemptAutoLogin('student-a', now: baseTime), isTrue);
    expect(
      await service.getRemainingAutoLoginAttempts('student-a', now: baseTime),
      2,
    );

    // Record 1st attempt at t=0
    await service.recordAutoLoginAttempt('student-a', now: baseTime);
    expect((await service.loadAutoLoginAttempts('student-a')).length, 1);

    // At t=10 min: rejected by 15-min minimum interval check
    final at10Min = baseTime.add(const Duration(minutes: 10));
    expect(
        await service.canAttemptAutoLogin('student-a', now: at10Min), isFalse);

    // Anti-race guard in recordAutoLoginAttempt: calling record at t=10min does not append
    await service.recordAutoLoginAttempt('student-a', now: at10Min);
    expect((await service.loadAutoLoginAttempts('student-a')).length, 1);

    // At t=15 min: interval elapsed, permitted
    final at15Min = baseTime.add(const Duration(minutes: 15));
    expect(
        await service.canAttemptAutoLogin('student-a', now: at15Min), isTrue);

    // Record 2nd attempt at t=16 min
    await service.recordAutoLoginAttempt(
      'student-a',
      now: baseTime.add(const Duration(minutes: 16)),
    );
    expect((await service.loadAutoLoginAttempts('student-a')).length, 2);

    // Quota reached: at t=36 min, canAttempt is false, remaining is 0
    final at36Min = baseTime.add(const Duration(minutes: 36));
    expect(
        await service.canAttemptAutoLogin('student-a', now: at36Min), isFalse);
    expect(
      await service.getRemainingAutoLoginAttempts('student-a', now: at36Min),
      0,
    );

    // 61 minutes after the first attempt: first attempt expires, quota opens up to 1
    final afterOneHour = baseTime.add(const Duration(minutes: 61));
    expect(
      await service.canAttemptAutoLogin('student-a', now: afterOneHour),
      isTrue,
    );
    expect(
      await service.getRemainingAutoLoginAttempts('student-a',
          now: afterOneHour),
      1,
    );

    // Manual login clears quota
    await service.clearAutoLoginAttempts('student-a');
    expect(
      await service.canAttemptAutoLogin(
        'student-a',
        now: at36Min,
      ),
      isTrue,
    );
    expect(
      await service.getRemainingAutoLoginAttempts(
        'student-a',
        now: at36Min,
      ),
      2,
    );
  });

  test('manual login rate limiter enforces 5 failures per hour', () async {
    final service = SessionService();
    final baseTime = DateTime(2026, 9, 16, 12, 0, 0);
    const user = 'manual-student';

    expect(await service.canAttemptManualLogin(user, now: baseTime), isTrue);

    // Record 4 failures
    for (var i = 0; i < 4; i++) {
      await service.recordManualLoginAttempt(
        user,
        now: baseTime.add(Duration(minutes: i * 2)),
      );
    }
    expect(
        await service.canAttemptManualLogin(user,
            now: baseTime.add(const Duration(minutes: 10))),
        isTrue);

    // 5th failure reaches the limit
    await service.recordManualLoginAttempt(
      user,
      now: baseTime.add(const Duration(minutes: 10)),
    );
    expect(
        await service.canAttemptManualLogin(user,
            now: baseTime.add(const Duration(minutes: 10))),
        isFalse);

    // Clear restores quota
    await service.clearManualLoginAttempts(user);
    expect(
        await service.canAttemptManualLogin(user,
            now: baseTime.add(const Duration(minutes: 10))),
        isTrue);
  });

  test(
      'security failure immediately triggers 24-hour cooldown, blocks auto-login, and resets',
      () async {
    final service = SessionService();
    final baseTime = DateTime(2026, 9, 16, 12, 0, 0);
    const user = 'sec-student';

    expect(await service.isInSecurityCooldown(user, now: baseTime), isFalse);
    expect(await service.canAttemptAutoLogin(user, now: baseTime), isTrue);

    // Single security failure immediately enters 24-hour cooldown
    await service.recordSecurityFailure(user, now: baseTime);
    expect(await service.isInSecurityCooldown(user, now: baseTime), isTrue);
    expect(
      await service.isInSecurityCooldown(
        user,
        now: baseTime.add(const Duration(hours: 23, minutes: 59)),
      ),
      isTrue,
    );
    expect(
      await service.canAttemptAutoLogin(
        user,
        now: baseTime.add(const Duration(hours: 2)),
      ),
      isFalse,
    );
    expect(
      await service.getRemainingAutoLoginAttempts(
        user,
        now: baseTime.add(const Duration(hours: 2)),
      ),
      0,
    );

    // After 24 hours: cooldown expired
    expect(
      await service.isInSecurityCooldown(
        user,
        now: baseTime.add(const Duration(hours: 24, minutes: 1)),
      ),
      isFalse,
    );

    // reset clears state
    await service.recordSecurityFailure(
      user,
      now: baseTime.add(const Duration(hours: 25)),
    );
    expect(
      await service.isInSecurityCooldown(
        user,
        now: baseTime.add(const Duration(hours: 25)),
      ),
      isTrue,
    );
    await service.resetSecurityFailures(user);
    expect(
      await service.isInSecurityCooldown(
        user,
        now: baseTime.add(const Duration(hours: 25)),
      ),
      isFalse,
    );
    expect(
      await service.canAttemptAutoLogin(
        user,
        now: baseTime.add(const Duration(hours: 25)),
      ),
      isTrue,
    );
  });

  test('sports login rate limiter enforces 5 attempts per hour', () async {
    final service = SessionService();
    final baseTime = DateTime(2026, 9, 16, 12, 0, 0);
    const user = 'sports-student';

    expect(await service.canAttemptSportsLogin(user, now: baseTime), isTrue);

    for (var i = 0; i < 5; i++) {
      await service.recordSportsLoginAttempt(
        user,
        now: baseTime.add(Duration(minutes: i * 2)),
      );
    }
    expect(
        await service.canAttemptSportsLogin(user,
            now: baseTime.add(const Duration(minutes: 15))),
        isFalse);

    await service.clearSportsLoginAttempts(user);
    expect(
        await service.canAttemptSportsLogin(user,
            now: baseTime.add(const Duration(minutes: 15))),
        isTrue);
  });

  test('auth circuit breaker marks, checks, and resets state per account',
      () async {
    final service = SessionService();
    const user = 'cb-student';

    expect(await service.isAuthCircuitBroken(user), isFalse);
    expect(await service.canAttemptAutoLogin(user), isTrue);

    await service.markAuthCircuitBroken(user);
    expect(await service.isAuthCircuitBroken(user), isTrue);
    expect(await service.canAttemptAutoLogin(user), isFalse);
    expect(await service.getRemainingAutoLoginAttempts(user), 0);

    // Another account is unaffected
    expect(await service.isAuthCircuitBroken('other-user'), isFalse);
    expect(await service.canAttemptAutoLogin('other-user'), isTrue);

    await service.resetAuthCircuitBreaker(user);
    expect(await service.isAuthCircuitBroken(user), isFalse);
    expect(await service.canAttemptAutoLogin(user), isTrue);

    // clearLoginArtifacts also clears circuit breaker
    await service.markAuthCircuitBroken(user);
    expect(await service.isAuthCircuitBroken(user), isTrue);
    await service.clearLoginArtifacts(user);
    expect(await service.isAuthCircuitBroken(user), isFalse);
  });

  test(
      'CredentialService.save clears circuit breaker, security cooldown, and auto-login attempts',
      () async {
    final sessionService = SessionService();
    final credService = CredentialService();
    const user = 'cred-user';

    await sessionService.markAuthCircuitBroken(user);
    await sessionService.recordSecurityFailure(user);
    await sessionService.recordAutoLoginAttempt(user);
    expect(await sessionService.isAuthCircuitBroken(user), isTrue);
    expect(await sessionService.isInSecurityCooldown(user), isTrue);
    expect((await sessionService.loadAutoLoginAttempts(user)).length, 1);

    await credService.save(user, 'new-secret-password');

    expect(await sessionService.isAuthCircuitBroken(user), isFalse);
    expect(await sessionService.isInSecurityCooldown(user), isFalse);
    expect(await sessionService.loadAutoLoginAttempts(user), isEmpty);
    expect(await sessionService.canAttemptAutoLogin(user), isTrue);
  });
}
