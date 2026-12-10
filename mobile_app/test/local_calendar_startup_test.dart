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
import 'package:salon_board_mobile/features/calendar/local_calendar_grid.dart';
import 'package:salon_board_mobile/features/pwa/pwa_screen.dart';
import 'package:salon_board_mobile/features/updates/mobile_update_service.dart';

class _SlowApi implements ApiClient {
  int sessionRequests = 0;
  final incomplete = Completer<Map<String, dynamic>>();

  @override
  Future<Map<String, dynamic>> openMobileSession({int? expectedMasterId}) {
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
  Future<bool> isPrimaryPhone() async => false;

  @override
  Future<bool> isReplicaPhone() async => false;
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
  Future<List<ServiceOption>> loadServices() async => [];

  @override
  Future<List<ClientOption>> searchClients(String query) async => [];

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

  final localDiagnostics = Completer<void>();

  @override
  Future<void> hydrate() => localDiagnostics.future;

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

class _Updates extends MobileUpdateService {
  final downloading = Completer<String>();

  @override
  Future<MobileUpdate?> checkForUpdate() async => const MobileUpdate(
        buildNumber: 7302,
        versionName: 'test',
        downloadUrl: 'https://example.test/app.apk',
        sha256: 'fake-test',
      );

  @override
  Future<String> download(MobileUpdate update) => downloading.future;
}

Widget _offlineApp(_SlowApi api, _OfflineSync sync) => MaterialApp(
      locale: const Locale('uk'),
      supportedLocales: const [Locale('uk')],
      localizationsDelegates: GlobalMaterialLocalizations.delegates,
      home: LoginScreen(apiClient: api, syncService: sync),
    );

void main() {
  testWidgets(
      'available update and suspended APK download do not block editing',
      (tester) async {
    tester.view.devicePixelRatio = 1;
    tester.view.physicalSize = const Size(390, 780);
    addTearDown(tester.view.resetDevicePixelRatio);
    addTearDown(tester.view.resetPhysicalSize);
    final api = _SlowApi();
    final sync = _OfflineSync();
    final updates = _Updates();
    await tester.pumpWidget(MaterialApp(
      locale: const Locale('uk'),
      supportedLocales: const [Locale('uk')],
      localizationsDelegates: GlobalMaterialLocalizations.delegates,
      home:
          PwaScreen(apiClient: api, syncService: sync, updateService: updates),
    ));
    await tester.pumpAndSettle();
    expect(find.byType(AlertDialog), findsNothing);
    await tester.tap(find.byTooltip('Меню календаря'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Доступне оновлення'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Завантажити'));
    await tester.pumpAndSettle();
    expect(find.byType(AlertDialog), findsNothing);
    final grid =
        tester.widget<LocalCalendarGrid>(find.byType(LocalCalendarGrid));
    final iso = DateFormat('yyyy-MM-dd').format(grid.start);
    await tester.tap(find.byKey(ValueKey('calendar-slot-$iso-09:30')));
    await tester.pumpAndSettle();
    expect(
        find.descendant(
            of: find.byType(AlertDialog), matching: find.text('09:30')),
        findsOneWidget);
    expect(updates.downloading.isCompleted, isFalse);
    updates.downloading.complete('/tmp/fake.apk');
    await tester.pumpAndSettle();
    expect(find.byType(AlertDialog), findsOneWidget);
    await tester.pumpWidget(const SizedBox());
    sync.status.dispose();
  });

  testWidgets(
    'warm launch shows local booking without a session or a network response',
    (tester) async {
      final api = _SlowApi();
      final sync = _OfflineSync();
      await tester.pumpWidget(_offlineApp(api, sync));
      await tester.pumpAndSettle();
      expect(find.byType(LocalCalendarGrid), findsOneWidget);
      expect(find.textContaining('Запис із телефона'), findsOneWidget);
      expect(find.text('Вебверсія'), findsNothing);
      expect(find.byTooltip('Вебверсія (потрібен інтернет)'), findsNothing);
      expect(api.sessionRequests, 0);
      await tester.pumpWidget(const SizedBox());
      sync.status.dispose();
    },
  );

  testWidgets(
    'offline startup opens a three-column grid, pans, and switches to one day',
    (tester) async {
      tester.view.devicePixelRatio = 1;
      tester.view.physicalSize = const Size(390, 780);
      addTearDown(tester.view.resetDevicePixelRatio);
      addTearDown(tester.view.resetPhysicalSize);
      final api = _SlowApi();
      final sync = _OfflineSync();
      await tester.pumpWidget(_offlineApp(api, sync));
      await tester.pumpAndSettle();
      final grid = tester.widget<LocalCalendarGrid>(
        find.byType(LocalCalendarGrid),
      );
      final first = DateFormat('yyyy-MM-dd').format(grid.start);
      final next =
          DateFormat('yyyy-MM-dd').format(addCalendarDays(grid.start, 1));
      final fourth =
          DateFormat('yyyy-MM-dd').format(addCalendarDays(grid.start, 3));
      Finder heading(String iso) =>
          find.byKey(ValueKey('calendar-header-$iso'));
      expect(tester.getSize(heading(first)).width, closeTo(130, 0.01));
      expect(tester.getTopLeft(heading(fourth)).dx, closeTo(390, 0.01));
      expect(tester.getTopLeft(heading(next)).dx, closeTo(130, 0.01));
      final firstTop = tester.getTopLeft(heading(first)).dy;
      final slot = find.byKey(ValueKey('calendar-slot-$first-10:30'));
      final beforeScroll = tester.getTopLeft(slot).dy;
      await tester.dragFrom(const Offset(180, 410), const Offset(0, -110));
      await tester.pumpAndSettle();
      expect(tester.getTopLeft(slot).dy, lessThan(beforeScroll - 50));
      expect(tester.getTopLeft(heading(first)).dy, firstTop);
      await tester.dragFrom(const Offset(315, 410), const Offset(-180, 0));
      await tester.pumpAndSettle();
      expect(tester.getTopLeft(heading(first)).dx, lessThan(-100));
      final horizontal = tester.widget<SingleChildScrollView>(
        find.byKey(const ValueKey('calendar-horizontal-scroll')),
      );
      final anchorIndex = (horizontal.controller!.offset / 130 + .01).floor();
      final anchorIso = DateFormat('yyyy-MM-dd')
          .format(addCalendarDays(grid.start, anchorIndex));
      await tester.tap(find.byKey(const ValueKey('calendar-1-day-mode')));
      await tester.pumpAndSettle();
      expect(tester.getSize(heading(anchorIso)).width, closeTo(390, 0.01));
      expect(tester.getTopLeft(heading(anchorIso)).dx, closeTo(0, 0.1));
      expect(api.sessionRequests, 0);
      await tester.pumpWidget(const SizedBox());
      sync.status.dispose();
    },
  );

  testWidgets('an offline empty slot opens the editor with its date and time', (
    tester,
  ) async {
    tester.view.devicePixelRatio = 1;
    tester.view.physicalSize = const Size(390, 780);
    addTearDown(tester.view.resetDevicePixelRatio);
    addTearDown(tester.view.resetPhysicalSize);
    final api = _SlowApi();
    final sync = _OfflineSync();
    await tester.pumpWidget(_offlineApp(api, sync));
    await tester.pumpAndSettle();
    final grid = tester.widget<LocalCalendarGrid>(
      find.byType(LocalCalendarGrid),
    );
    final iso = DateFormat('yyyy-MM-dd').format(grid.start);
    await tester.tap(find.byKey(ValueKey('calendar-slot-$iso-09:30')));
    await tester.pumpAndSettle();
    final dialog = find.byType(AlertDialog);
    expect(dialog, findsOneWidget);
    expect(
      find.descendant(of: dialog, matching: find.text('09:30')),
      findsOneWidget,
    );
    expect(
      find.descendant(
        of: dialog,
        matching: find.text(DateFormat('dd.MM.yyyy').format(grid.start)),
      ),
      findsOneWidget,
    );
    expect(api.sessionRequests, 0);
    await tester.pumpWidget(const SizedBox());
    sync.status.dispose();
  });
}
