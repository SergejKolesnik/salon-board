import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_localizations/flutter_localizations.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:intl/intl.dart';
import 'package:salon_board_mobile/core/api/api_client.dart';
import 'package:salon_board_mobile/core/db/local_database.dart';
import 'package:salon_board_mobile/core/sync/sync_service.dart';
import 'package:salon_board_mobile/core/sync/sync_status.dart';
import 'package:salon_board_mobile/features/auth/login_screen.dart';
import 'package:salon_board_mobile/features/calendar/calendar_models.dart';

class _SlowApi implements ApiClient {
  int sessionRequests = 0;
  final incomplete = Completer<Map<String, dynamic>>();

  @override
  Future<Map<String, dynamic>> openMobileSession() {
    sessionRequests++;
    return incomplete.future;
  }

  @override
  Future<bool> hasSession() async => false;

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class _CachedDb implements LocalDatabase {
  @override
  Future<List<Map<String, Object?>>> loadMasters() async => [
        {'server_id': 7, 'name': 'Тест'},
      ];

  @override
  Future<CachedSchedule> loadSchedule(DateTime start, DateTime end) async =>
      CachedSchedule(
        breaks: [],
        appointments: [
          CalendarAppointment.fromDb({
            'local_id': 'fake-1',
            'master_id': 7,
            'client_name': 'Запис із телефона',
            'service': 'Тестова послуга',
            'appt_date': DateFormat('yyyy-MM-dd').format(start),
            'start_time': '11:00',
            'duration_min': 60,
            'version': 0,
            'is_pending': 1,
          }),
        ],
      );

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class _OfflineSync implements SyncService {
  @override
  final database = _CachedDb();

  @override
  final status = ValueNotifier(
    const SyncStatus(isOnline: false, isSyncing: false),
  );

  @override
  Future<void> hydrate() async {}

  @override
  Future<Map<String, Object?>> accountProfile() async => {
        'role': 'master',
        'master_id': 7,
      };

  @override
  Future<void> syncNow() async {}

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

void main() {
  testWidgets(
    'warm launch shows local booking without a session or a network response',
    (tester) async {
      final api = _SlowApi();
      final sync = _OfflineSync();
      await tester.pumpWidget(
        MaterialApp(
          locale: const Locale('uk'),
          supportedLocales: const [Locale('uk')],
          localizationsDelegates: GlobalMaterialLocalizations.delegates,
          home: LoginScreen(apiClient: api, syncService: sync),
        ),
      );
      await tester.pumpAndSettle();
      expect(find.textContaining('Запис із телефона'), findsOneWidget);
      expect(api.sessionRequests, 0);
      await tester.pumpWidget(const SizedBox());
      sync.status.dispose();
    },
  );
}
