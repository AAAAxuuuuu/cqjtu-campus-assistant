import 'package:campus_app/features/auth/auth_providers.dart';
import 'package:campus_app/features/auth/web_login_binder.dart';
import 'package:campus_app/features/electricity/electricity_providers.dart';
import 'package:campus_app/features/settings/settings_providers.dart';
import 'package:campus_app/pages/electricity_page.dart';
import 'package:campus_app/providers/runtime_mode.dart';
import 'package:campus_app/providers/shared.dart';
import 'package:campus_app/services/academic_web_bridge.dart';
import 'package:campus_platform/services/session_service.dart';
import 'package:core/models/course.dart';
import 'package:core/models/dorm_room.dart';
import 'package:core/models/exam.dart';
import 'package:core/models/grade.dart';
import 'package:core/models/study_progress.dart';
import 'package:data/data.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

class _FakeAcademicWebBridge implements AcademicWebBridge {
  int reloadCalls = 0;

  @override
  Future<void> reloadWithNewSession({
    Duration timeout = const Duration(seconds: 12),
  }) async {
    reloadCalls++;
  }

  @override
  void dispose() {}

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class _TrackingDirectGateway extends DirectSchoolCampusGateway {
  _TrackingDirectGateway({super.sessionStore});

  final List<bool> elecForceRefreshValues = [];
  int resetBreakerCalls = 0;

  @override
  Future<void> resetAuthCircuitBreaker(String username) async {
    resetBreakerCalls++;
    await super.resetAuthCircuitBreaker(username);
  }

  @override
  Future<String> getElecBalance(
    String username,
    String password, {
    bool forceRefresh = false,
    Map<String, String>? dormParams,
  }) async {
    elecForceRefreshValues.add(forceRefresh);
    return '48.20';
  }

  @override
  Future<String> getCampusCardBalance(
    String username,
    String password, {
    bool forceRefresh = false,
  }) async => '100.00';

  @override
  Future<({List<Course> courses, String remark})> getSchedule(
    String username,
    String password, {
    String? semester,
    bool forceRefresh = false,
  }) async => (courses: <Course>[], remark: '');

  @override
  Future<({Map<String, String> summary, List<Grade> grades})> getGrades(
    String username,
    String password, {
    String semester = '',
    bool forceRefresh = false,
  }) async => (summary: <String, String>{}, grades: <Grade>[]);

  @override
  Future<GradeDetail> getGradeDetail(
    String username,
    String password, {
    required Grade grade,
    bool forceRefresh = false,
  }) async => const GradeDetail(items: [], totalScore: '');

  @override
  Future<StudyProgressData> getStudyProgress(
    String username,
    String password, {
    bool forceRefresh = false,
  }) async => const StudyProgressData(
    groups: [],
    currentSemester: '',
    currentSemesterCourses: [],
  );

  @override
  Future<List<Exam>> getExams(
    String username,
    String password, {
    String? semester,
    bool forceRefresh = false,
  }) async => const [];

  @override
  Future<String> rechargeElec(
    String username,
    double amount, {
    String? password,
    Map<String, String>? dormParams,
  }) async => 'ok';

  @override
  Future<String> getPayCodeToken(String username, {String? password}) async =>
      'token';

  @override
  Future<String> getCampusCardAlipayUrl(
    String username,
    double amount, {
    String? password,
  }) async => '';
}

class _FixedDormRoomNotifier extends DormRoomNotifier {
  @override
  Future<DormRoom?> build() async => const DormRoom(
    campusName: '科学城校区',
    garden: DormGarden.deYuan,
    buildingNumber: 1,
    roomNumber: '101',
  );
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUp(() {
    FlutterSecureStorage.setMockInitialValues({});
    SharedPreferences.setMockInitialValues({});
  });

  test(
    'WebLoginBinder.bind resets security cooldown and does not trigger zoveTokenRefreshProvider',
    () async {
      final sessionService = SessionService();
      final gateway = _TrackingDirectGateway(sessionStore: sessionService);
      final bridge = _FakeAcademicWebBridge();
      const user = '632400000001';

      await sessionService.markAuthCircuitBroken(user);
      await sessionService.recordSecurityFailure(user);
      await sessionService.recordManualLoginAttempt(user);

      final container = ProviderContainer(
        overrides: [
          campusRuntimeModeProvider.overrideWithValue(
            CampusRuntimeMode.localAndroid,
          ),
          sessionServiceProvider.overrideWithValue(sessionService),
          campusGatewayProvider.overrideWithValue(gateway),
          academicWebBridgeProvider.overrideWithValue(bridge),
        ],
      );
      addTearDown(container.dispose);

      final initialZoveSignal = container.read(zoveTokenRefreshProvider);
      final initialSessionSignal = container.read(sessionUpdateProvider);

      await container
          .read(webLoginBinderProvider)
          .bind(
            username: user,
            result: {
              'ticket': '',
              'casCookies': 'CASTGC=tgt-new',
              'jwgCookies': 'bzb_jsxsd=sess-new',
              'ecardCookies': 'SESSION=ecard-new',
              'zoveToken': '',
            },
          );

      expect(await sessionService.isAuthCircuitBroken(user), isFalse);
      expect(await sessionService.isInSecurityCooldown(user), isFalse);
      expect(await sessionService.loadManualLoginAttempts(user), isEmpty);
      expect(gateway.resetBreakerCalls, greaterThanOrEqualTo(1));
      expect(bridge.reloadCalls, 1);
      expect(container.read(sessionUpdateProvider), initialSessionSignal + 1);
      expect(container.read(zoveTokenRefreshProvider), initialZoveSignal);
    },
  );

  testWidgets('ElectricityPage triggers force refresh on entry', (
    tester,
  ) async {
    final sessionService = SessionService();
    final gateway = _TrackingDirectGateway(sessionStore: sessionService);

    await tester.pumpWidget(
      ProviderScope(
        overrides: [
          campusRuntimeModeProvider.overrideWithValue(
            CampusRuntimeMode.localAndroid,
          ),
          sessionServiceProvider.overrideWithValue(sessionService),
          campusGatewayProvider.overrideWithValue(gateway),
          dormRoomProvider.overrideWith(_FixedDormRoomNotifier.new),
        ],
        child: const MaterialApp(home: ElectricityPage()),
      ),
    );

    final container = ProviderScope.containerOf(
      tester.element(find.byType(ElectricityPage)),
    );
    container.read(credentialsProvider.notifier).set('632400000001', 'secret');
    await tester.pumpAndSettle();

    expect(gateway.elecForceRefreshValues, contains(true));
    expect(container.read(electricityProvider).data, '48.20');
  });
}
