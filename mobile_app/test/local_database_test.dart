import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as path;
import 'package:sqflite_common_ffi/sqflite_ffi.dart';
import 'package:salon_board_mobile/core/db/local_database.dart';
import 'package:salon_board_mobile/features/calendar/calendar_models.dart';
import 'package:salon_board_mobile/features/calendar/weekly_appointment_dates.dart';

void main() {
  late LocalDatabase database;
  late String databasePath;

  setUpAll(() {
    sqfliteFfiInit();
    databaseFactory = databaseFactoryFfi;
  });

  setUp(() async {
    database = LocalDatabase();
    databasePath = path.join(await getDatabasesPath(), 'salon_board_mobile.db');
    await databaseFactory.deleteDatabase(databasePath);
  });

  tearDown(() async {
    await database.close();
    await databaseFactory.deleteDatabase(databasePath);
  });

  Future<CalendarAppointment> booking({
    CalendarAppointment? previous,
    String time = '10:00',
    int? selectedClientId,
  }) =>
      database.saveAppointment(
        localId: previous?.localId,
        serverId: previous?.serverId,
        masterId: 7,
        clientName: 'Тест',
        phone: '',
        service: 'Тестова послуга',
        serviceIds: const [],
        clientId: selectedClientId,
        date: '2026-11-06',
        startTime: time,
        durationMin: 60,
        notes: '',
        status: 'scheduled',
        baseVersion: previous?.version,
      );

  Map<String, dynamic> ack(String localId, int version, String action) => {
        'mappings': {
          'appointments': [
            {
              'local_id': localId,
              'server_id': 42,
              'server_version': version,
              'action': action,
            },
          ],
        },
        'errors': <Object>[],
      };

  Future<List<CalendarAppointment>> weekly(
    DateTime first, {
    int masterId = 7,
  }) =>
      database.saveWeeklyAppointments(
        dates: WeeklyAppointmentDates(first, 4),
        masterId: masterId,
        clientName: 'Новий тестовий клієнт',
        phone: '',
        service: 'Тестова послуга',
        serviceIds: const [],
        clientId: null,
        startTime: '10:00',
        durationMin: 60,
        notes: '',
        status: 'scheduled',
      );

  Map<String, dynamic> remoteVisit(int id, String time,
          {String? uuid, bool deleted = false}) =>
      {
        'id': id,
        'uuid': uuid ?? 'test-visit-$id',
        'master_id': 7,
        'client_name': 'Тест',
        'service': 'Тестова послуга',
        'appt_date': '2026-11-06',
        'start_time': time,
        'duration_min': 60,
        'version': deleted ? 3 : 2,
        'deleted_at': deleted ? '2026-11-06T12:01:00Z' : null,
      };

  test('a new offline client is searchable and durable and can be reused',
      () async {
    await database.setAccountProfile('master', 7);
    final original = await booking();
    expect(original.clientId, isNegative);
    final sentBefore = (await database.preparePushBatch()).single;
    final first = jsonDecode(sentBefore['data_json'] as String) as Map;
    expect(first['client_id'], isNull);
    expect(first['series_client_ref'], isNotEmpty);
    await database.close();
    database = LocalDatabase();
    final card = (await database.searchClients('Тест')).single;
    expect(card.id, original.clientId);
    expect((await database.preparePushBatch()).single['mutation_id'],
        sentBefore['mutation_id']);
    final next = await booking(time: '14:30', selectedClientId: card.id);
    expect(next.clientId, original.clientId);
    final batch = await database.preparePushBatch();
    expect(batch, hasLength(2));
    expect(
        batch
            .map((x) => (jsonDecode(x['data_json'] as String)
                as Map)['series_client_ref'])
            .toSet(),
        {first['series_client_ref']});
    expect((await database.searchClients('Тест')), hasLength(1));
  });

  test('primary keeps existing and queued v4 data despite cloud changes',
      () async {
    await database.setAccountProfile('master', 7);
    final day = DateTime(2026, 11, 6);
    await database.saveBootstrap({
      'server_time': '2026-11-06T10:00:00Z',
      'appointments': [remoteVisit(50, '12:30')],
    });
    final local = await booking();
    final originalMutation = (await database.preparePushBatch()).single;
    expect(await (await database.database).getVersion(), 4);
    await database.close();
    database = LocalDatabase();

    // Any pull before mode selection must not wipe already visible bookings.
    await database.applyPull({
      'server_time': '2026-11-06T10:05:00Z',
      'changes': {
        'appointments': [
          remoteVisit(50, '12:30', deleted: true),
        ]
      },
    });
    expect(await database.enablePrimaryPhone(), isTrue);
    expect(await database.enableReplicaPhone(), isFalse);
    await database.applyPushResult(
      ack(local.localId, 1, 'create'),
      sentBatch: [originalMutation],
    );
    await database.applyPull({
      'server_time': '2026-11-06T11:00:00Z',
      'changes': {
        'appointments': [
          remoteVisit(42, '19:30', uuid: local.localId, deleted: true),
          remoteVisit(50, '16:30'),
          remoteVisit(80, '17:30'),
        ]
      },
    });
    await expectLater(
        database.setAccountProfile('master', 8), throwsStateError);
    await database.close();
    database = LocalDatabase();
    expect(await database.isPrimaryPhone(), isTrue);
    final restored = (await database.loadSchedule(day, day)).appointments;
    expect(restored.map((x) => x.startTime), ['10:00', '12:30']);
    expect((await database.searchClients('Тест')).single.id, local.clientId);
    expect(await database.pendingCount(), 0);
  });

  test('an explicitly selected replica still accepts cloud moves and deletes',
      () async {
    await database.setAccountProfile('master', 7);
    final day = DateTime(2026, 11, 6);
    await database.saveBootstrap({
      'server_time': '2026-11-06T10:00:00Z',
      'appointments': [remoteVisit(50, '12:30')],
    });
    expect(await database.enableReplicaPhone(), isTrue);
    await database.applyPull({
      'server_time': '2026-11-06T11:00:00Z',
      'changes': {
        'appointments': [remoteVisit(50, '17:30')]
      },
    });
    expect(
        (await database.loadSchedule(day, day)).appointments.single.startTime,
        '17:30');
    await database.applyPull({
      'server_time': '2026-11-06T12:00:00Z',
      'changes': {
        'appointments': [remoteVisit(50, '17:30', deleted: true)]
      },
    });
    expect((await database.loadSchedule(day, day)).appointments, isEmpty);
  });

  test('the confirmed local calendar and its unsent edit survive reopening',
      () async {
    await database.setAccountProfile('master', 7);
    final initial = await booking();
    final sent = await database.preparePushBatch();
    await database.applyPushResult(
      ack(initial.localId, 3, 'create'),
      sentBatch: sent,
    );
    final day = DateTime(2026, 11, 6);
    final loaded = (await database.loadSchedule(day, day)).appointments.single;
    await booking(previous: loaded, time: '13:30');

    await database.close();
    database = LocalDatabase();
    final restored =
        (await database.loadSchedule(day, day)).appointments.single;
    expect(restored.localId, initial.localId);
    expect(restored.startTime, '13:30');
    expect(await database.accountProfile(), {'role': 'master', 'master_id': 7});
    expect(await database.pendingCount(), 1);
  });

  test('weekly dates stay on Wednesday across year and DST boundaries', () {
    final dates = WeeklyAppointmentDates(DateTime(2026, 12, 30, 15), 3);
    expect(dates.isoDates, ['2026-12-30', '2027-01-06', '2027-01-13']);
    final autumn = WeeklyAppointmentDates(DateTime(2026, 10, 21), 4);
    expect(autumn.items.every((date) => date.weekday == DateTime.wednesday),
        isTrue);
    expect(autumn.isoDates,
        ['2026-10-21', '2026-10-28', '2026-11-04', '2026-11-11']);
    expect(() => WeeklyAppointmentDates(DateTime(2026, 12, 30), 27),
        throwsRangeError);
  });

  test('weekly booking saves all dates and retry identities across restart',
      () async {
    final saved = await weekly(DateTime(2026, 12, 9));
    expect(saved.map((item) => item.date),
        ['2026-12-09', '2026-12-16', '2026-12-23', '2026-12-30']);
    expect(saved.map((item) => item.startTime).toSet(), {'10:00'});
    final initial = await database.preparePushBatch();
    expect(initial.length, 4);
    final refs = initial
        .map((row) => (jsonDecode(row['data_json'] as String)
            as Map)['series_client_ref'])
        .toSet();
    expect(refs.single, isA<String>());
    expect(initial.map((row) => row['mutation_id']).toSet().length, 4);
    expect(initial.map((row) => row['local_id']).toSet().length, 4);
    await database.close();
    final retry = await database.preparePushBatch();
    expect(retry.map((row) => row['mutation_id']),
        initial.map((row) => row['mutation_id']));
    expect(retry.map((row) => row['data_json']),
        initial.map((row) => row['data_json']));
    final visible = await database.loadSchedule(
        DateTime(2026, 12, 9), DateTime(2026, 12, 30));
    expect(visible.appointments.length, 4);
    expect(visible.appointments.every((item) => item.isPending), isTrue);
  });

  test(
      'editing a yet-unconfirmed occurrence retains its new-client series identity',
      () async {
    final saved = await weekly(DateTime(2026, 12, 9));
    final occurrence = saved.first;
    final initial = await database.preparePushBatch();
    final originalMutation =
        initial.firstWhere((item) => item['local_id'] == occurrence.localId);
    final expected = (jsonDecode(originalMutation['data_json'] as String)
        as Map)['series_client_ref'];
    expect(expected, isA<String>());
    await database.saveAppointment(
      localId: occurrence.localId,
      serverId: null,
      masterId: 7,
      clientName: occurrence.clientName,
      phone: occurrence.phone,
      service: occurrence.service,
      serviceIds: occurrence.serviceIds,
      clientId: null,
      date: occurrence.date,
      startTime: '12:00',
      durationMin: 60,
      notes: '',
      status: 'scheduled',
      baseVersion: 0,
    );
    await database.applyPushResult(
      ack(occurrence.localId, 1, 'create'),
      sentBatch: initial,
    );
    final db = await database.database;
    final pending = await db.query('pending_changes',
        where: 'local_id=?', whereArgs: [occurrence.localId]);
    final data = jsonDecode(pending.single['data_json'] as String) as Map;
    expect(data['series_client_ref'], expected);
    expect(data['start_time'], '12:00');
  });

  test('any clash rolls back whole weekly series including outbox', () async {
    await database.saveBootstrap({
      'appointments': [
        {
          'id': 125,
          'uuid': 'cached-other',
          'master_id': 7,
          'client_name': 'Інший тест',
          'appt_date': '2026-12-16',
          'start_time': '10:00',
          'duration_min': 60,
          'service': 'Тест'
        },
      ],
    });
    await database.saveBreak(
      localId: null,
      serverId: null,
      masterId: 7,
      date: '2026-12-30',
      startTime: '10:30',
      endTime: '11:30',
      label: 'Зайнято',
      baseVersion: null,
    );
    final pending = await database.pendingCount();
    await expectLater(
      weekly(DateTime(2026, 12, 9)),
      throwsA(isA<WeeklyAppointmentConflict>().having(
        (error) => error.dates,
        'dates',
        ['2026-12-16', '2026-12-30'],
      )),
    );
    final visible = await database.loadSchedule(
        DateTime(2026, 12, 9), DateTime(2026, 12, 30));
    expect(visible.appointments.map((item) => item.localId), ['cached-other']);
    expect(await database.pendingCount(), pending);
  });

  test(
    'keeps a newer offline edit when an older create is acknowledged',
    () async {
      final initial = await booking();
      final first = await database.preparePushBatch();
      await booking(previous: initial, time: '12:00');
      await database.close();
      final retry = await database.preparePushBatch();
      expect(retry.single['mutation_id'], first.single['mutation_id']);
      expect(retry.single['data_json'], first.single['data_json']);
      await database.applyPushResult(
        ack(initial.localId, 1, 'create'),
        sentBatch: retry,
      );
      final visible = await database.loadSchedule(
        DateTime(2026, 11, 6),
        DateTime(2026, 11, 6),
      );
      expect(visible.appointments.single.startTime, '12:00');
      expect(visible.appointments.single.isPending, isTrue);
      final next = await database.preparePushBatch();
      expect(next.single['action'], 'update');
      expect(next.single['server_id'], 42);
      expect(next.single['base_version'], 1);
      expect(next.single['mutation_id'], isNot(first.single['mutation_id']));
      await database.applyPushResult(
        ack(initial.localId, 2, 'update'),
        sentBatch: next,
      );
      expect(await database.pendingCount(), 0);
    },
  );

  test('keeps a local deletion after a create is already in flight', () async {
    final initial = await booking();
    final first = await database.preparePushBatch();
    await database.deleteAppointment(initial);
    expect(await database.countAppointments(), 0);
    expect((await database.preparePushBatch()).single['action'], 'create');
    await database.applyPushResult(
      ack(initial.localId, 1, 'create'),
      sentBatch: first,
    );
    final next = await database.preparePushBatch();
    expect(next.single['action'], 'delete');
    expect(next.single['server_id'], 42);
    await database.applyPushResult(
      ack(initial.localId, 2, 'delete'),
      sentBatch: next,
    );
    expect(await database.countAppointments(), 0);
    expect(await database.pendingCount(), 0);
  });

  test('schema 3 upgrades without clearing cached records or waiting edits',
      () async {
    final initial = await booking();
    final db = await database.database;
    await db.execute('DROP TABLE in_flight_changes');
    await db.execute('ALTER TABLE sync_events DROP COLUMN operation_id');
    await db.setVersion(3);
    await database.close();

    expect(await database.countAppointments(), 1);
    expect(await database.pendingCount(), 1);
    final sent = await database.preparePushBatch();
    expect(sent.single['local_id'], initial.localId);
    expect(
        (await database.recentSyncEvents()).single.containsKey('operation_id'),
        isTrue);
  });

  test('editing an earlier local card does not drop its server id', () async {
    final initial = await booking();
    final first = await database.preparePushBatch();
    await database.applyPushResult(
      ack(initial.localId, 1, 'create'),
      sentBatch: first,
    );
    await booking(previous: initial, time: '12:30');
    final next = await database.preparePushBatch();
    expect(next.single['action'], 'update');
    expect(next.single['server_id'], 42);
    expect(next.single['base_version'], 1);
  });

  test(
      'stores a booking locally before sync and removes it from the outbox on ack',
      () async {
    final saved = await database.saveAppointment(
      localId: null,
      serverId: null,
      masterId: 7,
      clientName: 'Олена Клієнтка',
      phone: '+380501234567',
      service: 'Чистка',
      serviceIds: [3],
      clientId: null,
      date: '2026-11-06',
      startTime: '10:30',
      durationMin: 60,
      notes: 'Перша зустріч',
      status: 'scheduled',
      baseVersion: null,
    );

    expect(await database.pendingCount(), 1);
    final local = await database.loadSchedule(
      DateTime(2026, 11, 6),
      DateTime(2026, 11, 6),
    );
    expect(local.appointments.single.clientName, 'Олена Клієнтка');
    expect(local.appointments.single.isPending, isTrue);
    expect(
      (await database.recentSyncEvents()).single['event_type'],
      'saved_local',
    );

    await database.applyPushResult({
      'mappings': {
        'appointments': [
          {
            'local_id': saved.localId,
            'server_id': 42,
            'server_version': 1,
            'action': 'create',
          },
        ],
        'breaks': [],
        'clients': [],
      },
      'errors': [],
    });

    expect(await database.pendingCount(), 0);
    final synced = await database.loadSchedule(
      DateTime(2026, 11, 6),
      DateTime(2026, 11, 6),
    );
    expect(synced.appointments.single.serverId, 42);
    expect(synced.appointments.single.isPending, isFalse);
    expect(
      (await database.recentSyncEvents(limit: 2))
          .map((event) => event['event_type']),
      contains('synced'),
    );
  });

  test(
    'keeps a local edit when bootstrap contains the older server row',
    () async {
      final saved = await database.saveAppointment(
        localId: null,
        serverId: null,
        masterId: 7,
        clientName: 'Локальне ім’я',
        phone: '',
        service: 'Чистка',
        serviceIds: const [],
        clientId: null,
        date: '2026-11-06',
        startTime: '11:00',
        durationMin: 60,
        notes: '',
        status: 'scheduled',
        baseVersion: null,
      );

      await database.saveBootstrap({
        'server_time': '2026-11-06T10:00:00Z',
        'masters': const [],
        'services': const [],
        'clients': const [],
        'breaks': const [],
        'appointments': [
          {
            'id': 42,
            'uuid': saved.localId,
            'master_id': 7,
            'client_name': 'Старе ім’я з хмари',
            'service': 'Чистка',
            'service_ids': const [],
            'appt_date': '2026-11-06',
            'start_time': '11:00',
            'duration_min': 60,
            'status': 'scheduled',
            'version': 1,
          },
        ],
      });

      final local = await database.loadSchedule(
        DateTime(2026, 11, 6),
        DateTime(2026, 11, 6),
      );
      expect(local.appointments.single.clientName, 'Локальне ім’я');
      expect(local.appointments.single.isPending, isTrue);
      expect(await database.pendingCount(), 1);
    },
  );

  test('records rejected changes and supports an explicit retry', () async {
    final saved = await database.saveAppointment(
      localId: null,
      serverId: null,
      masterId: 7,
      clientName: 'Конфлікт',
      phone: '',
      service: 'Чистка',
      serviceIds: const [],
      clientId: null,
      date: '2026-11-06',
      startTime: '11:00',
      durationMin: 60,
      notes: '',
      status: 'scheduled',
      baseVersion: null,
    );

    await database.applyPushResult({
      'mappings': {'appointments': [], 'breaks': [], 'clients': []},
      'errors': [
        {
          'type': 'appointment',
          'local_id': saved.localId,
          'detail': 'Цей час вже зайнятий у майстра',
        },
      ],
    });

    expect(await database.pendingCount(), 1);
    expect(await database.failedCount(), 1);
    expect(await database.pendingChanges(), isEmpty);
    final local = await database.loadSchedule(
      DateTime(2026, 11, 6),
      DateTime(2026, 11, 6),
    );
    expect(
      local.appointments.single.syncError,
      'Цей час вже зайнятий у майстра',
    );
    expect(await database.retryFailedChanges(), 1);
    expect(await database.failedCount(), 0);
    expect((await database.pendingChanges()).single['local_id'], saved.localId);
  });

  test('recovers a stale pending row without replaying or losing the edit',
      () async {
    final initial = await booking();
    await database.applyPushResult(ack(initial.localId, 1, 'create'));
    final next = await booking(
      previous: (await database.loadSchedule(
              DateTime(2026, 11, 6), DateTime(2026, 11, 6)))
          .appointments
          .single,
      time: '13:00',
    );
    final sent = await database.preparePushBatch();
    await database.applyPushResult({
      'errors': [
        {
          'type': 'appointment',
          'local_id': next.localId,
          'status_code': 409,
          'detail': LocalDatabase.appointmentVersionConflict,
        }
      ],
    }, sentBatch: sent);
    expect(await database.retryFailedChanges(), 0);
    expect(await database.preparePushBatch(), isEmpty);
    expect(await database.pendingAppointmentConflictIds(), [42]);
    await database.applyPull({
      'server_time': '2026-11-06T12:00:00Z',
      'changes': {
        'appointments': [
          {
            'id': 42,
            'uuid': 'different-canonical-id',
            'master_id': 7,
            'appt_date': '2026-11-06',
            'start_time': '11:00',
            'duration_min': 60,
            'version': 2,
            'last_mutation_id': 'server-edit',
          },
        ],
      },
    });
    final pending = (await database.failedChanges()).single;
    expect(jsonDecode(pending['remote_json'] as String)['start_time'], '11:00');
    expect(jsonDecode(pending['data_json'] as String)['start_time'], '13:00');
    expect(await database.pendingAppointmentConflictIds(), isEmpty);
    await database.keepLocalAppointment(next.localId,
        expectedRemote: '{}',
        expectedMutation: pending['mutation_id'] as String);
    expect(await database.preparePushBatch(), isEmpty);
    await database.keepLocalAppointment(next.localId,
        expectedRemote: pending['remote_json'] as String,
        expectedMutation: pending['mutation_id'] as String);
    final resent = (await database.preparePushBatch()).single;
    expect(jsonDecode(resent['data_json'] as String)['version'], 2);
    expect(jsonDecode(resent['data_json'] as String)['start_time'], '13:00');
  });

  test('does not retry unresolved remote conflicts automatically', () async {
    final saved = await database.saveAppointment(
      localId: null,
      serverId: null,
      masterId: 7,
      clientName: 'Конфлікт версій',
      phone: '',
      service: 'Чистка',
      serviceIds: const [],
      clientId: null,
      date: '2026-11-06',
      startTime: '11:00',
      durationMin: 60,
      notes: '',
      status: 'scheduled',
      baseVersion: null,
    );
    await database.applyPushResult({
      'mappings': {'appointments': [], 'breaks': [], 'clients': []},
      'errors': [
        {
          'type': 'appointment',
          'local_id': saved.localId,
          'detail': 'Запис змінено на іншому пристрої',
        },
      ],
    });
    await database.applyPull({
      'server_time': '2026-11-06T10:00:00Z',
      'changes': {
        'appointments': [
          {
            'id': 42,
            'uuid': saved.localId,
            'master_id': 7,
            'client_name': 'Серверна версія',
            'service': 'Чистка',
            'appt_date': '2026-11-06',
            'start_time': '11:00',
            'duration_min': 60,
            'status': 'scheduled',
            'version': 2,
            'last_mutation_id': 'remote-change',
          },
        ],
      },
    });
    expect(await database.retryFailedChanges(), 0);
    expect(await database.pendingChanges(), isEmpty);
  });

  test(
    'migrates the read-only v1 cache without losing cached appointments',
    () async {
      final db = await databaseFactory.openDatabase(
        databasePath,
        options: OpenDatabaseOptions(
          version: 1,
          onCreate: (db, _) async {
            await db.execute(
              'CREATE TABLE masters_cache (server_id INTEGER PRIMARY KEY, uuid TEXT, name TEXT, color TEXT, initials TEXT, updated_at TEXT, deleted_at TEXT, version INTEGER)',
            );
            await db.execute(
              'CREATE TABLE services_cache (server_id INTEGER PRIMARY KEY, uuid TEXT, name TEXT, sort_order INTEGER, updated_at TEXT, deleted_at TEXT, version INTEGER)',
            );
            await db.execute(
              'CREATE TABLE clients_cache (server_id INTEGER PRIMARY KEY, uuid TEXT, first_name TEXT, last_name TEXT, phone TEXT, birthday TEXT, telegram_chat_id TEXT, notes TEXT, created_at TEXT, updated_at TEXT, deleted_at TEXT, version INTEGER)',
            );
            await db.execute(
              'CREATE TABLE appointments_cache (server_id INTEGER PRIMARY KEY, uuid TEXT, master_id INTEGER, client_id INTEGER, client_name TEXT, phone TEXT, service TEXT, appt_date TEXT, start_time TEXT, duration_min INTEGER, notes TEXT, status TEXT, created_at TEXT, updated_at TEXT, deleted_at TEXT, version INTEGER)',
            );
            await db.execute(
              'CREATE TABLE breaks_cache (server_id INTEGER PRIMARY KEY, uuid TEXT, master_id INTEGER, break_date TEXT, start_time TEXT, end_time TEXT, label TEXT, updated_at TEXT, deleted_at TEXT, version INTEGER)',
            );
            await db.execute(
              'CREATE TABLE sync_meta (key TEXT PRIMARY KEY, value TEXT)',
            );
            await db.insert('appointments_cache', {
              'server_id': 42,
              'uuid': 'appt-42',
              'master_id': 7,
              'client_name': 'Збережений запис',
              'phone': '',
              'service': 'Чистка',
              'appt_date': '2026-11-06',
              'start_time': '11:00',
              'duration_min': 60,
              'notes': '',
              'status': 'scheduled',
              'version': 1,
            });
          },
        ),
      );
      await db.close();

      final migrated = await database.loadSchedule(
        DateTime(2026, 11, 6),
        DateTime(2026, 11, 6),
      );
      expect(migrated.appointments.single.serverId, 42);
      expect(migrated.appointments.single.clientName, 'Збережений запис');
    },
  );
}
