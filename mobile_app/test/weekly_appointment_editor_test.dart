import 'package:flutter/material.dart';
import 'package:flutter_localizations/flutter_localizations.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:salon_board_mobile/core/db/local_database.dart';
import 'package:salon_board_mobile/features/calendar/appointment_editor.dart';
import 'package:salon_board_mobile/features/calendar/calendar_models.dart';
import 'package:salon_board_mobile/features/calendar/weekly_appointment_dates.dart';

class _EditorCache implements LocalDatabase {
  _EditorCache([this.services = const []]);
  final List<ServiceOption> services;

  @override
  Future<List<ServiceOption>> loadServices() async => services;
  @override
  Future<List<ClientOption>> searchClients(String query) async => [];
  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

void main() {
  testWidgets('new booking requires explicit services and independent minutes',
      (tester) async {
    AppointmentDraft? result;
    final db = _EditorCache(const [
      ServiceOption(id: 1, name: 'Чистка', durationMin: 60),
      ServiceOption(id: 2, name: 'Догляд', durationMin: 90),
    ]);
    await tester.pumpWidget(MaterialApp(
      home: Scaffold(body: Builder(builder: (context) => TextButton(
        onPressed: () async {
          result = await showDialog<AppointmentDraft>(
            context: context,
            builder: (_) => AppointmentEditor(
              database: db,
              initialDate: DateTime(2026, 12, 9),
            ),
          );
        },
        child: const Text('Відкрити'),
      ))),
    ));
    await tester.tap(find.text('Відкрити'));
    await tester.pumpAndSettle();
    final minutes = find.widgetWithText(TextFormField, 'Тривалість, хв *');
    String duration() => tester.widget<TextFormField>(minutes).controller!.text;
    expect(tester.widgetList<FilterChip>(find.byType(FilterChip))
        .where((chip) => chip.selected), isEmpty);
    expect(duration(), isEmpty);
    await tester.enterText(
        find.widgetWithText(TextFormField, 'Ім’я клієнта *'), 'Тест');
    await tester.ensureVisible(find.text('Догляд'));
    await tester.tap(find.text('Догляд'));
    await tester.pumpAndSettle();
    expect(duration(), isEmpty);
    await tester.tap(find.text('Зберегти'));
    await tester.pumpAndSettle();
    expect(find.text('Вкажіть від 5 до 600 хвилин'), findsOneWidget);
    await tester.enterText(minutes, '30');
    await tester.ensureVisible(find.text('Чистка'));
    for (var i = 0; i < 2; i++) {
      await tester.tap(find.text('Чистка'));
      await tester.pumpAndSettle();
      expect(duration(), '30');
    }
    await tester.tap(find.text('Зберегти'));
    await tester.pumpAndSettle();
    expect(result?.serviceIds, [2]);
    expect(result?.durationMin, 30);
  });

  testWidgets(
      'weekly option submits a new client and leaves values on conflict',
      (tester) async {
    AppointmentDraft? observed;
    var submissions = 0;
    final db = _EditorCache();
    await tester.pumpWidget(MaterialApp(
      locale: const Locale('uk'),
      supportedLocales: const [Locale('uk')],
      localizationsDelegates: GlobalMaterialLocalizations.delegates,
      home: Scaffold(
          body: Builder(
              builder: (context) => TextButton(
                    child: const Text('Відкрити'),
                    onPressed: () => showDialog<AppointmentDraft>(
                      context: context,
                      builder: (_) => AppointmentEditor(
                        database: db,
                        initialDate: DateTime(2026, 12, 9),
                        initialTime: const TimeOfDay(hour: 14, minute: 30),
                        onSaveWeekly: (draft) async {
                          observed = draft;
                          submissions++;
                          if (submissions == 1) {
                            throw WeeklyAppointmentConflict(['2026-12-16']);
                          }
                        },
                      ),
                    ),
                  ))),
    ));
    await tester.tap(find.text('Відкрити'));
    await tester.pumpAndSettle();
    expect(tester.widget<SwitchListTile>(find.byType(SwitchListTile)).value,
        isFalse);
    await tester.enterText(
        find.widgetWithText(TextFormField, 'Ім’я клієнта *'), 'Новий Тест');
    await tester.enterText(
        find.widgetWithText(TextFormField, 'Послуга *'), 'Тестова послуга');
    await tester.enterText(
        find.widgetWithText(TextFormField, 'Тривалість, хв *'), '30');
    FocusManager.instance.primaryFocus?.unfocus();
    await tester.ensureVisible(find.byType(SwitchListTile));
    await tester.tap(find.byType(SwitchListTile));
    await tester.pumpAndSettle();
    expect(find.textContaining('Щосереди'), findsOneWidget);
    await tester.tap(find.text('Зберегти 4 записів'));
    await tester.pumpAndSettle();
    expect(find.textContaining('16.12.2026'), findsOneWidget);
    expect(observed?.durationMin, 30);
    expect(observed?.clientId, isNull);
    expect(observed?.clientName, 'Новий Тест');
    expect(observed?.startTime, '14:30');
    expect(observed?.weeklyDates?.isoDates,
        ['2026-12-09', '2026-12-16', '2026-12-23', '2026-12-30']);
    await tester.tap(find.text('Зберегти 4 записів'));
    await tester.pumpAndSettle();
    expect(submissions, 2);
    expect(find.text('Новий запис'), findsNothing);
  });
}
