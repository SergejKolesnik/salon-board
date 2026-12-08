import 'package:flutter/material.dart';
import 'package:flutter_localizations/flutter_localizations.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:salon_board_mobile/core/db/local_database.dart';
import 'package:salon_board_mobile/features/calendar/appointment_editor.dart';
import 'package:salon_board_mobile/features/calendar/calendar_models.dart';
import 'package:salon_board_mobile/features/calendar/weekly_appointment_dates.dart';

class _EditorCache implements LocalDatabase {
  @override
  Future<List<ServiceOption>> loadServices() async => [];
  @override
  Future<List<ClientOption>> searchClients(String query) async => [];
  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

void main() {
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
    FocusManager.instance.primaryFocus?.unfocus();
    await tester.ensureVisible(find.byType(SwitchListTile));
    await tester.tap(find.byType(SwitchListTile));
    await tester.pumpAndSettle();
    expect(find.textContaining('Щосереди'), findsOneWidget);
    await tester.tap(find.text('Зберегти 4 записів'));
    await tester.pumpAndSettle();
    expect(find.textContaining('16.12.2026'), findsOneWidget);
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
