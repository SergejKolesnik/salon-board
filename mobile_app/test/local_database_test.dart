import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as path;
import 'package:sqflite_common_ffi/sqflite_ffi.dart';
import 'package:salon_board_mobile/core/db/local_database.dart';
import 'package:salon_board_mobile/features/calendar/calendar_models.dart';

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
  }) =>
      database.saveAppointment(
        localId: previous?.localId,
        serverId: previous?.serverId,
        masterId: 7,
        clientName: 'Тест',
        phone: '',
        service: 'Тестова послуга',
        serviceIds: const [],
        clientId: null,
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
