import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:intl/intl.dart';
import 'package:path/path.dart' as path;
import 'package:sqflite/sqflite.dart';
import 'package:uuid/uuid.dart';

import '../../features/calendar/calendar_models.dart';
import '../../features/calendar/weekly_appointment_dates.dart';

/// Local source of truth for the mobile calendar and its durable sync queue.
class LocalDatabase {
  LocalDatabase({Uuid? uuid}) : _uuid = uuid ?? const Uuid();

  static const _databaseVersion = 4;

  final Uuid _uuid;
  Database? _database;
  String? _databasePath;

  Future<Database> get database async {
    final existing = _database;
    if (existing != null) return existing;

    final dbPath = await getDatabasesPath();
    final fullPath = path.join(dbPath, 'salon_board_mobile.db');
    final db = await openDatabase(
      fullPath,
      version: _databaseVersion,
      onCreate: _createSchema,
      onUpgrade: _upgradeSchema,
    );
    _databasePath = fullPath;
    _database = db;
    return db;
  }

  Future<bool> isPrimaryPhone() async =>
      await getMeta('primary_phone_scope') != null;

  Future<bool> isReplicaPhone() async =>
      await getMeta('replica_phone') == 'yes';

  Future<bool> enableReplicaPhone() async {
    final db = await database;
    return db.transaction((txn) async {
      if (await _metaValue(txn, 'primary_phone_scope') != null) return false;
      await _putMeta(txn, 'replica_phone', 'yes');
      // Recover any rows intentionally skipped before the role was chosen.
      await _putMeta(txn, 'last_sync_at', '');
      return true;
    });
  }

  Future<bool> enablePrimaryPhone() async {
    final db = await database;
    return db.transaction((txn) async {
      final scope = await _metaValue(txn, 'account_scope');
      final synced = await _metaValue(txn, 'last_sync_at');
      if (scope == null ||
          !scope.startsWith('master:') ||
          DateTime.tryParse(synced ?? '') == null) return false;
      await _putMeta(txn, 'primary_phone_scope', scope);
      await _putMeta(txn, 'replica_phone', 'no');
      return true;
    });
  }

  Future<String?> _metaValue(DatabaseExecutor db, String key) async {
    final rows = await db.query('sync_meta',
        columns: ['value'], where: 'key=?', whereArgs: [key], limit: 1);
    return rows.isEmpty ? null : rows.first['value'] as String?;
  }

  /// Saves a full server snapshot while retaining edits waiting in the outbox.
  Future<void> saveBootstrap(Map<String, dynamic> payload) async {
    final db = await database;
    await db.transaction((txn) async {
      final primary = await _metaValue(txn, 'primary_phone_scope') != null;
      final replica = await _metaValue(txn, 'replica_phone') == 'yes';
      await _upsertReferenceRows(txn, 'masters_cache', payload['masters']);
      await _upsertReferenceRows(txn, 'services_cache', payload['services']);
      if (!primary)
        await _upsertReferenceRows(txn, 'clients_cache', payload['clients'],
            updateExisting: replica);
      await _applyRemoteRows(txn, 'appointments', payload['appointments'],
          protectPrimary: primary, updateExisting: replica);
      await _applyRemoteRows(txn, 'breaks', payload['breaks'],
          protectPrimary: primary, updateExisting: replica);
      await _putMeta(
        txn,
        'last_sync_at',
        payload['server_time']?.toString() ?? '',
      );
    });
  }

  /// Applies a delta response without replacing any record with pending edits.
  Future<void> applyPull(Map<String, dynamic> payload) async {
    final changes = payload['changes'] as Map? ?? const {};
    final db = await database;
    await db.transaction((txn) async {
      final primary = await _metaValue(txn, 'primary_phone_scope') != null;
      final replica = await _metaValue(txn, 'replica_phone') == 'yes';
      await _upsertReferenceRows(txn, 'masters_cache', changes['masters']);
      await _upsertReferenceRows(txn, 'services_cache', changes['services']);
      if (!primary)
        await _upsertReferenceRows(txn, 'clients_cache', changes['clients'],
            updateExisting: replica);
      await _applyRemoteRows(txn, 'appointments', changes['appointments'],
          protectPrimary: primary, updateExisting: replica);
      await _applyRemoteRows(txn, 'breaks', changes['breaks'],
          protectPrimary: primary, updateExisting: replica);
      await _putMeta(
        txn,
        'last_sync_at',
        payload['server_time']?.toString() ?? '',
      );
    });
  }

  Future<CachedSchedule> loadSchedule(DateTime start, DateTime end) async {
    final db = await database;
    final fmt = DateFormat('yyyy-MM-dd');
    final startIso = fmt.format(start);
    final endIso = fmt.format(end);
    final appointmentRows = await db.rawQuery(
      '''SELECT a.*, p.error_text AS sync_error, p.remote_json AS remote_json,
                CASE WHEN p.id IS NULL THEN 0 ELSE 1 END AS is_pending
         FROM appointments_cache a
         LEFT JOIN pending_changes p ON p.entity_type='appointments' AND p.local_id=a.local_id
         WHERE a.appt_date >= ? AND a.appt_date <= ? AND a.deleted_at IS NULL
         ORDER BY a.appt_date, a.start_time, a.local_id''',
      [startIso, endIso],
    );
    final breakRows = await db.rawQuery(
      '''SELECT b.*, p.error_text AS sync_error, p.remote_json AS remote_json,
                CASE WHEN p.id IS NULL THEN 0 ELSE 1 END AS is_pending
         FROM breaks_cache b
         LEFT JOIN pending_changes p ON p.entity_type='breaks' AND p.local_id=b.local_id
         WHERE b.break_date >= ? AND b.break_date <= ? AND b.deleted_at IS NULL
         ORDER BY b.break_date, b.start_time, b.local_id''',
      [startIso, endIso],
    );

    return CachedSchedule(
      appointments: appointmentRows.map(CalendarAppointment.fromDb).toList(),
      breaks: breakRows.map(CalendarBreak.fromDb).toList(),
    );
  }

  Future<List<ServiceOption>> loadServices() async {
    final db = await database;
    final rows = await db.query(
      'services_cache',
      where: 'deleted_at IS NULL',
      orderBy: 'sort_order, server_id',
    );
    return rows.map(ServiceOption.fromDb).toList();
  }

  Future<List<ClientOption>> searchClients(String query) async {
    final db = await database;
    final normalized = '%${query.trim()}%';
    final rows = await db.query(
      'clients_cache',
      where:
          "deleted_at IS NULL AND (first_name LIKE ? OR last_name LIKE ? OR phone LIKE ?)",
      whereArgs: [normalized, normalized, normalized],
      orderBy: 'first_name, last_name',
    );
    return rows.map(ClientOption.fromDb).toList();
  }

  Future<List<Map<String, Object?>>> loadMasters() async {
    final db = await database;
    return db.query(
      'masters_cache',
      where: 'deleted_at IS NULL',
      orderBy: 'server_id',
    );
  }

  /// Writes a booking and its outbox mutation atomically before the UI confirms.
  Future<CalendarAppointment> saveAppointment({
    required String? localId,
    required int? serverId,
    required int masterId,
    required String clientName,
    required String phone,
    required String service,
    required List<int> serviceIds,
    required int? clientId,
    required String date,
    required String startTime,
    required int durationMin,
    required String notes,
    required String status,
    required int? baseVersion,
  }) async {
    final db = await database;
    return db.transaction(
      (txn) => _saveAppointment(
        txn,
        localId: localId,
        serverId: serverId,
        masterId: masterId,
        clientName: clientName,
        phone: phone,
        service: service,
        serviceIds: serviceIds,
        clientId: clientId,
        date: date,
        startTime: startTime,
        durationMin: durationMin,
        notes: notes,
        status: status,
        baseVersion: baseVersion,
      ),
    );
  }

  /// Saves all occurrences and their independent sync mutations or none at
  /// all. The server still validates each occurrence against its live schedule.
  Future<List<CalendarAppointment>> saveWeeklyAppointments({
    required WeeklyAppointmentDates dates,
    required int masterId,
    required String clientName,
    required String phone,
    required String service,
    required List<int> serviceIds,
    required int? clientId,
    required String startTime,
    required int durationMin,
    required String notes,
    required String status,
  }) async {
    final entries = dates.isoDates;
    final db = await database;
    final start = _timeMinutes(startTime);
    if (durationMin < 5 || durationMin > 600 || start + durationMin > 1440) {
      throw ArgumentError('A weekly appointment must end on the same day.');
    }
    return db.transaction((txn) async {
      final conflicts = await _weeklyConflicts(
        txn,
        dates: entries,
        masterId: masterId,
        start: start,
        end: start + durationMin,
      );
      if (conflicts.isNotEmpty) {
        throw WeeklyAppointmentConflict(conflicts);
      }
      // Create one local client for the whole series, in the same transaction.
      final selectedClient =
          clientId ?? await _newLocalClient(txn, masterId, clientName, phone);
      final appointments = <CalendarAppointment>[];
      for (final date in entries) {
        appointments.add(await _saveAppointment(
          txn,
          localId: null,
          serverId: null,
          masterId: masterId,
          clientName: clientName,
          phone: phone,
          service: service,
          serviceIds: serviceIds,
          clientId: selectedClient,
          date: date,
          startTime: startTime,
          durationMin: durationMin,
          notes: notes,
          status: status,
          baseVersion: null,
        ));
      }
      return appointments;
    });
  }

  Future<List<String>> _weeklyConflicts(
    Transaction txn, {
    required List<String> dates,
    required int masterId,
    required int start,
    required int end,
  }) async {
    final args = <Object?>[masterId, ...dates];
    final placeholders = List.filled(dates.length, '?').join(',');
    final appointments = await txn.query(
      'appointments_cache',
      columns: ['appt_date', 'start_time', 'duration_min'],
      where:
          'deleted_at IS NULL AND master_id=? AND appt_date IN ($placeholders)',
      whereArgs: args,
    );
    final breaks = await txn.query(
      'breaks_cache',
      columns: ['break_date', 'start_time', 'end_time'],
      where:
          'deleted_at IS NULL AND master_id=? AND break_date IN ($placeholders)',
      whereArgs: args,
    );
    final conflicts = <String>{};
    for (final row in appointments) {
      final otherStart = _timeMinutes(row['start_time'] as String);
      final otherEnd = otherStart + (row['duration_min'] as int);
      if (start < otherEnd && end > otherStart) {
        conflicts.add(row['appt_date'] as String);
      }
    }
    for (final row in breaks) {
      final otherStart = _timeMinutes(row['start_time'] as String);
      final otherEnd = _timeMinutes(row['end_time'] as String);
      if (start < otherEnd && end > otherStart) {
        conflicts.add(row['break_date'] as String);
      }
    }
    return conflicts.toList()..sort();
  }

  int _timeMinutes(String value) {
    final parts = value.split(':');
    return int.parse(parts[0]) * 60 + int.parse(parts[1]);
  }

  // Negative directory IDs are private to SQLite. The UUID is sent using
  // the existing master-scoped, idempotent client reference in the API.
  Future<int?> _newLocalClient(
      Transaction txn, int masterId, String name, String phone,
      {String? reference}) async {
    final parts = name.trim().split(RegExp(r'\s+'));
    if (name.trim().isEmpty && phone.trim().isEmpty) return null;
    final next = (await txn.rawQuery(
      'SELECT MIN(server_id) FROM clients_cache WHERE server_id < 0',
    ))
        .single
        .values
        .first as int?;
    final id = (next ?? 0) - 1;
    await txn.insert('clients_cache', {
      'server_id': id,
      'uuid': 'phone:$masterId:${reference ?? _uuid.v4()}',
      'first_name': parts.first,
      'last_name': parts.skip(1).join(' '),
      'phone': phone.trim(),
    });
    return id;
  }

  Future<String?> _clientReference(
      Transaction txn, int? id, int masterId) async {
    if (id == null || id >= 0) return null;
    final rows = await txn.query('clients_cache',
        columns: ['uuid'], where: 'server_id=?', whereArgs: [id], limit: 1);
    final prefix = 'phone:$masterId:';
    final uuid = rows.isEmpty ? null : rows.first['uuid']?.toString();
    if (uuid == null || !uuid.startsWith(prefix)) {
      throw StateError('Локальну картку клієнта не знайдено.');
    }
    return uuid.substring(prefix.length);
  }

  Future<CalendarAppointment> _saveAppointment(
    Transaction txn, {
    required String? localId,
    required int? serverId,
    required int masterId,
    required String clientName,
    required String phone,
    required String service,
    required List<int> serviceIds,
    required int? clientId,
    required String date,
    required String startTime,
    required int durationMin,
    required String notes,
    required String status,
    required int? baseVersion,
  }) async {
    final key = localId ?? _uuid.v4();
    final mutationId = _uuid.v4();
    final pending = await txn.query(
      'pending_changes',
      columns: ['action', 'data_json'],
      where: 'entity_type=? AND local_id=?',
      whereArgs: ['appointments', key],
      limit: 1,
    );
    String? oldClientRef;
    if (clientId == null && pending.isNotEmpty) {
      final old = jsonDecode(pending.first['data_json'] as String) as Map;
      if (old['client_name'] == clientName.trim() &&
          old['phone'] == phone.trim()) {
        oldClientRef = old['series_client_ref'] as String?;
      }
    }
    if (clientId == null && oldClientRef != null) {
      final existing = await txn.query('clients_cache',
          columns: ['server_id'],
          where: 'uuid=? AND server_id < 0',
          whereArgs: ['phone:$masterId:$oldClientRef'],
          limit: 1);
      if (existing.isNotEmpty) clientId = _asInt(existing.first['server_id']);
    }
    final localClientId = clientId ??
        await _newLocalClient(txn, masterId, clientName, phone,
            reference: oldClientRef);
    final clientRef = await _clientReference(txn, localClientId, masterId);
    final values = <String, Object?>{
      'local_id': key,
      'server_id': serverId,
      'uuid': key,
      'master_id': masterId,
      'client_id': localClientId,
      'client_name': clientName.trim(),
      'phone': phone.trim(),
      'service': service.trim(),
      'service_ids': jsonEncode(serviceIds),
      'appt_date': date,
      'start_time': startTime,
      'duration_min': durationMin,
      'notes': notes.trim(),
      'status': status,
      'deleted_at': null,
      'version': baseVersion ?? 0,
    };
    final known = await _knownServerBooking(txn, 'appointments_cache', key);
    if (serverId == null && known.$1 != null) {
      serverId = known.$1;
      baseVersion = known.$2;
      values['server_id'] = serverId;
      values['version'] = baseVersion ?? 0;
    }
    await txn.insert(
      'appointments_cache',
      values,
      conflictAlgorithm: ConflictAlgorithm.replace,
    );
    final action = serverId == null ||
            (pending.isNotEmpty && pending.first['action'] == 'create')
        ? 'create'
        : 'update';
    final data = <String, Object?>{
      'uuid': key,
      'master_id': masterId,
      'client_id': clientRef == null ? localClientId : null,
      'client_name': clientName.trim(),
      'phone': phone.trim(),
      'service': service.trim(),
      'service_ids': serviceIds,
      'appt_date': date,
      'start_time': startTime,
      'duration_min': durationMin,
      'notes': notes.trim(),
      'status': status,
      'version': baseVersion,
    };
    if (clientRef != null) data['series_client_ref'] = clientRef;
    await _putPending(
      txn,
      entityType: 'appointments',
      localId: key,
      serverId: serverId,
      action: action,
      mutationId: mutationId,
      baseVersion: baseVersion,
      data: data,
    );
    await _insertSyncEvent(
      txn,
      eventType: 'saved_local',
      entityType: 'appointments',
      localId: key,
      operationId: mutationId,
      description: '$date $startTime · збережено на телефоні',
    );
    return CalendarAppointment(
      localId: key,
      serverId: serverId,
      masterId: masterId,
      clientId: localClientId,
      clientName: clientName.trim(),
      service: service.trim(),
      serviceIds: serviceIds,
      date: date,
      startTime: startTime,
      durationMin: durationMin,
      status: status,
      phone: phone.trim(),
      notes: notes.trim(),
      version: baseVersion ?? 0,
      isPending: true,
      syncError: null,
    );
  }

  Future<void> deleteAppointment(CalendarAppointment appointment) async {
    final db = await database;
    await db.transaction((txn) async {
      final existing = await txn.query(
        'appointments_cache',
        columns: ['server_id', 'version'],
        where: 'local_id=?',
        whereArgs: [appointment.localId],
        limit: 1,
      );
      final cached =
          existing.isEmpty ? const <String, Object?>{} : existing.first;
      final serverId = appointment.serverId ?? _asInt(cached['server_id']);
      final baseVersion = appointment.serverId == null
          ? _asInt(cached['version']) ?? appointment.version
          : appointment.version;
      final sent = await txn.query(
        'in_flight_changes',
        columns: ['mutation_id'],
        where: 'entity_type=? AND local_id=?',
        whereArgs: ['appointments', appointment.localId],
        limit: 1,
      );
      if (serverId == null && sent.isEmpty) {
        await txn.delete(
          'appointments_cache',
          where: 'local_id=?',
          whereArgs: [appointment.localId],
        );
        await txn.delete(
          'pending_changes',
          where: 'entity_type=? AND local_id=?',
          whereArgs: ['appointments', appointment.localId],
        );
        await _insertSyncEvent(
          txn,
          eventType: 'saved_local',
          entityType: 'appointments',
          localId: appointment.localId,
          description: 'Видалення збережено на телефоні',
        );
        return;
      }
      await txn.update(
        'appointments_cache',
        {'deleted_at': DateTime.now().toUtc().toIso8601String()},
        where: 'local_id=?',
        whereArgs: [appointment.localId],
      );
      final mutationId = _uuid.v4();
      await _putPending(
        txn,
        entityType: 'appointments',
        localId: appointment.localId,
        serverId: serverId,
        action: 'delete',
        mutationId: mutationId,
        baseVersion: baseVersion,
        data: {'version': baseVersion},
      );
      await _insertSyncEvent(
        txn,
        eventType: 'saved_local',
        entityType: 'appointments',
        localId: appointment.localId,
        operationId: mutationId,
        description: 'Видалення збережено на телефоні',
      );
    });
  }

  Future<CalendarBreak> saveBreak({
    required String? localId,
    required int? serverId,
    required int masterId,
    required String date,
    required String startTime,
    required String endTime,
    required String label,
    required int? baseVersion,
  }) async {
    final db = await database;
    final key = localId ?? _uuid.v4();
    final mutationId = _uuid.v4();
    await db.transaction((txn) async {
      final known = await _knownServerBooking(txn, 'breaks_cache', key);
      if (serverId == null && known.$1 != null) {
        serverId = known.$1;
        baseVersion = known.$2;
      }
      await txn.insert(
          'breaks_cache',
          {
            'local_id': key,
            'server_id': serverId,
            'uuid': key,
            'master_id': masterId,
            'break_date': date,
            'start_time': startTime,
            'end_time': endTime,
            'label': label.trim(),
            'version': baseVersion ?? 0,
            'deleted_at': null,
          },
          conflictAlgorithm: ConflictAlgorithm.replace);
      final previous = await txn.query(
        'pending_changes',
        columns: ['action'],
        where: 'entity_type=? AND local_id=?',
        whereArgs: ['breaks', key],
        limit: 1,
      );
      final action = serverId == null ||
              (previous.isNotEmpty && previous.first['action'] == 'create')
          ? 'create'
          : 'update';
      await _putPending(
        txn,
        entityType: 'breaks',
        localId: key,
        serverId: serverId,
        action: action,
        mutationId: mutationId,
        baseVersion: baseVersion,
        data: {
          'uuid': key,
          'master_id': masterId,
          'break_date': date,
          'start_time': startTime,
          'end_time': endTime,
          'label': label.trim(),
          'version': baseVersion,
        },
      );
      await _insertSyncEvent(
        txn,
        eventType: 'saved_local',
        entityType: 'breaks',
        localId: key,
        operationId: mutationId,
        description: '$date $startTime · збережено на телефоні',
      );
    });
    return CalendarBreak(
      localId: key,
      serverId: serverId,
      masterId: masterId,
      date: date,
      startTime: startTime,
      endTime: endTime,
      label: label.trim(),
      version: baseVersion ?? 0,
      isPending: true,
    );
  }

  Future<void> deleteBreak(CalendarBreak item) async {
    final db = await database;
    await db.transaction((txn) async {
      final existing = await txn.query(
        'breaks_cache',
        columns: ['server_id', 'version'],
        where: 'local_id=?',
        whereArgs: [item.localId],
        limit: 1,
      );
      final cached =
          existing.isEmpty ? const <String, Object?>{} : existing.first;
      final serverId = item.serverId ?? _asInt(cached['server_id']);
      final baseVersion = item.serverId == null
          ? _asInt(cached['version']) ?? item.version
          : item.version;
      final sent = await txn.query(
        'in_flight_changes',
        columns: ['mutation_id'],
        where: 'entity_type=? AND local_id=?',
        whereArgs: ['breaks', item.localId],
        limit: 1,
      );
      if (serverId == null && sent.isEmpty) {
        await txn.delete(
          'breaks_cache',
          where: 'local_id=?',
          whereArgs: [item.localId],
        );
        await txn.delete(
          'pending_changes',
          where: 'entity_type=? AND local_id=?',
          whereArgs: ['breaks', item.localId],
        );
        await _insertSyncEvent(
          txn,
          eventType: 'saved_local',
          entityType: 'breaks',
          localId: item.localId,
          description: 'Видалення збережено на телефоні',
        );
        return;
      }
      await txn.update(
        'breaks_cache',
        {'deleted_at': DateTime.now().toUtc().toIso8601String()},
        where: 'local_id=?',
        whereArgs: [item.localId],
      );
      final mutationId = _uuid.v4();
      await _putPending(
        txn,
        entityType: 'breaks',
        localId: item.localId,
        serverId: serverId,
        action: 'delete',
        mutationId: mutationId,
        baseVersion: baseVersion,
        data: {'version': baseVersion},
      );
      await _insertSyncEvent(
        txn,
        eventType: 'saved_local',
        entityType: 'breaks',
        localId: item.localId,
        operationId: mutationId,
        description: 'Видалення збережено на телефоні',
      );
    });
  }

  Future<void> keepLocalAppointment(String localId,
      {String? expectedRemote, String? expectedMutation}) async {
    final db = await database;
    await db.transaction((txn) async {
      final rows = await txn.query(
        'pending_changes',
        columns: ['remote_json', 'data_json', 'mutation_id'],
        where: 'entity_type=? AND local_id=?',
        whereArgs: ['appointments', localId],
        limit: 1,
      );
      if (rows.isEmpty || rows.first['remote_json'] == null) return;
      if (expectedRemote != null &&
          (rows.first['remote_json'] != expectedRemote ||
              rows.first['mutation_id'] != expectedMutation)) return;
      await txn.delete(
        'in_flight_changes',
        where: 'entity_type=? AND local_id=?',
        whereArgs: ['appointments', localId],
      );
      final remote = jsonDecode(rows.first['remote_json'] as String) as Map;
      final data = jsonDecode(rows.first['data_json'] as String) as Map;
      final remoteVersion = _asInt(remote['version']) ?? 0;
      data['version'] = remoteVersion;
      await txn.update(
        'pending_changes',
        {
          'base_version': remoteVersion,
          'mutation_id': _uuid.v4(),
          'data_json': jsonEncode(data),
          'error_text': null,
          'remote_json': null,
        },
        where: 'entity_type=? AND local_id=?',
        whereArgs: ['appointments', localId],
      );
      await txn.update(
        'appointments_cache',
        {'version': remoteVersion},
        where: 'local_id=?',
        whereArgs: [localId],
      );
    });
  }

  Future<void> useServerAppointment(String localId,
      {String? expectedRemote, String? expectedMutation}) async {
    final db = await database;
    await db.transaction((txn) async {
      final rows = await txn.query(
        'pending_changes',
        columns: ['remote_json', 'mutation_id'],
        where: 'entity_type=? AND local_id=?',
        whereArgs: ['appointments', localId],
        limit: 1,
      );
      if (rows.isEmpty || rows.first['remote_json'] == null) return;
      if (expectedRemote != null &&
          (rows.first['remote_json'] != expectedRemote ||
              rows.first['mutation_id'] != expectedMutation)) return;
      await txn.delete(
        'in_flight_changes',
        where: 'entity_type=? AND local_id=?',
        whereArgs: ['appointments', localId],
      );
      final remote = jsonDecode(rows.first['remote_json'] as String) as Map;
      final remoteId = _asInt(remote['id']);
      if (remoteId != null) {
        final key = (remote['uuid']?.toString().trim().isNotEmpty ?? false)
            ? remote['uuid'].toString()
            : 'server:$remoteId';
        await txn.insert(
          'appointments_cache',
          _mapScheduleRow('appointments', remote, key),
          conflictAlgorithm: ConflictAlgorithm.replace,
        );
      }
      await txn.delete(
        'pending_changes',
        where: 'entity_type=? AND local_id=?',
        whereArgs: ['appointments', localId],
      );
    });
  }

  Future<void> keepLocalBreak(String localId) async {
    final db = await database;
    await db.transaction((txn) async {
      final rows = await txn.query(
        'pending_changes',
        columns: ['remote_json', 'data_json'],
        where: 'entity_type=? AND local_id=?',
        whereArgs: ['breaks', localId],
        limit: 1,
      );
      if (rows.isEmpty || rows.first['remote_json'] == null) return;
      await txn.delete(
        'in_flight_changes',
        where: 'entity_type=? AND local_id=?',
        whereArgs: ['breaks', localId],
      );
      final remote = jsonDecode(rows.first['remote_json'] as String) as Map;
      final data = jsonDecode(rows.first['data_json'] as String) as Map;
      final remoteVersion = _asInt(remote['version']) ?? 0;
      data['version'] = remoteVersion;
      await txn.update(
        'pending_changes',
        {
          'base_version': remoteVersion,
          'mutation_id': _uuid.v4(),
          'data_json': jsonEncode(data),
          'error_text': null,
          'remote_json': null,
        },
        where: 'entity_type=? AND local_id=?',
        whereArgs: ['breaks', localId],
      );
      await txn.update(
        'breaks_cache',
        {'version': remoteVersion},
        where: 'local_id=?',
        whereArgs: [localId],
      );
    });
  }

  Future<void> useServerBreak(String localId) async {
    final db = await database;
    await db.transaction((txn) async {
      final rows = await txn.query(
        'pending_changes',
        columns: ['remote_json'],
        where: 'entity_type=? AND local_id=?',
        whereArgs: ['breaks', localId],
        limit: 1,
      );
      if (rows.isEmpty || rows.first['remote_json'] == null) return;
      await txn.delete(
        'in_flight_changes',
        where: 'entity_type=? AND local_id=?',
        whereArgs: ['breaks', localId],
      );
      final remote = jsonDecode(rows.first['remote_json'] as String) as Map;
      final remoteId = _asInt(remote['id']);
      if (remoteId != null) {
        final key = (remote['uuid']?.toString().trim().isNotEmpty ?? false)
            ? remote['uuid'].toString()
            : 'server:$remoteId';
        await txn.insert(
          'breaks_cache',
          _mapScheduleRow('breaks', remote, key),
          conflictAlgorithm: ConflictAlgorithm.replace,
        );
      }
      await txn.delete(
        'pending_changes',
        where: 'entity_type=? AND local_id=?',
        whereArgs: ['breaks', localId],
      );
    });
  }

  Future<List<Map<String, Object?>>> pendingChanges() async {
    final db = await database;
    return db.query(
      'pending_changes',
      where: "COALESCE(error_text, '') = ''",
      orderBy: 'created_at, id',
    );
  }

  /// Freeze the sent payload durably before starting network I/O. An edit made
  /// during delivery stays in pending_changes; an ambiguous retry resends the
  /// exact same mutation, not a newer payload with the same local record ID.
  Future<List<Map<String, Object?>>> preparePushBatch() async {
    final db = await database;
    return db.transaction((txn) async {
      await txn.execute("""
        DELETE FROM in_flight_changes
        WHERE NOT EXISTS (
          SELECT 1 FROM pending_changes AS p
          WHERE p.entity_type=in_flight_changes.entity_type AND p.local_id=in_flight_changes.local_id
        )
      """);
      await txn.execute("""
        INSERT OR IGNORE INTO in_flight_changes
          (entity_type,local_id,server_id,action,mutation_id,base_version,data_json,created_at)
        SELECT entity_type,local_id,server_id,action,mutation_id,base_version,data_json,created_at
        FROM pending_changes WHERE COALESCE(error_text,'') = ''
      """);
      return txn.query('in_flight_changes', orderBy: 'created_at, local_id');
    });
  }

  Future<bool> hasReadyUnsentChanges() async {
    final db = await database;
    final rows = await db.rawQuery("""
      SELECT 1 FROM pending_changes AS p
      WHERE COALESCE(p.error_text, '') = '' AND NOT EXISTS (
        SELECT 1 FROM in_flight_changes AS sent
        WHERE p.entity_type=sent.entity_type AND p.local_id=sent.local_id
      ) LIMIT 1
    """);
    return rows.isNotEmpty;
  }

  /// Returns failed outbox items with human-readable context for diagnostics.
  Future<List<Map<String, Object?>>> failedChanges() async {
    final db = await database;
    return db.query(
      'pending_changes',
      where: "COALESCE(error_text, '') <> ''",
      orderBy: 'created_at DESC, id DESC',
      limit: 50,
    );
  }

  static const appointmentVersionConflict = 'Запис змінено на іншому пристрої';

  Future<List<int>> pendingAppointmentConflictIds() async {
    final db = await database;
    final rows = await db.rawQuery(
      "SELECT DISTINCT server_id FROM pending_changes WHERE entity_type='appointments' "
      "AND error_text=? AND remote_json IS NULL AND server_id>0 ORDER BY server_id LIMIT 20",
      [appointmentVersionConflict],
    );
    return rows.map((row) => row['server_id'] as int).toList();
  }

  /// Requeues failed changes that do not need an explicit conflict decision.
  Future<int> retryFailedChanges() async {
    final db = await database;
    return db.update(
        'pending_changes',
        {
          'error_text': null,
        },
        where: "COALESCE(error_text, '') <> '' AND remote_json IS NULL "
            "AND NOT (entity_type='appointments' AND error_text=?)",
        whereArgs: [appointmentVersionConflict]);
  }

  /// Stores one local sync event; diagnostics must never block a sync operation.
  Future<void> recordSyncEvent({
    required String eventType,
    String? entityType,
    String? localId,
    String? description,
  }) async {
    final db = await database;
    try {
      await db.transaction(
        (txn) => _insertSyncEvent(
          txn,
          eventType: eventType,
          entityType: entityType,
          localId: localId,
          description: description,
        ),
      );
    } catch (_) {
      // Auxiliary diagnostics must not turn a successful data sync into a failure.
    }
  }

  Future<void> _insertSyncEvent(
    DatabaseExecutor txn, {
    required String eventType,
    String? entityType,
    String? localId,
    String? operationId,
    String? description,
  }) async {
    await txn.insert('sync_events', {
      'event_type': eventType,
      'entity_type': entityType,
      'local_id': localId,
      'operation_id': operationId,
      'description': description,
      'created_at': DateTime.now().toUtc().toIso8601String(),
    });
    await txn.rawDelete('''
      DELETE FROM sync_events WHERE id NOT IN
        (SELECT id FROM sync_events ORDER BY id DESC LIMIT 200)
    ''');
  }

  /// Adds a compact local audit entry without storing credentials or request bodies.
  Future<String> _scheduleEventLabel(
    DatabaseExecutor txn,
    String entityType,
    String localId,
  ) async {
    final isAppointment = entityType == 'appointments';
    final rows = await txn.query(
      isAppointment ? 'appointments_cache' : 'breaks_cache',
      columns: isAppointment
          ? ['appt_date', 'start_time']
          : ['break_date', 'start_time'],
      where: 'local_id=?',
      whereArgs: [localId],
      limit: 1,
    );
    if (rows.isEmpty) return '';
    final row = rows.first;
    final rawDate =
        (row[isAppointment ? 'appt_date' : 'break_date'] ?? '').toString();
    final parsedDate = DateTime.tryParse(rawDate);
    final date =
        parsedDate == null ? rawDate : DateFormat('dd.MM').format(parsedDate);
    final time = (row['start_time'] ?? '').toString();
    return [date, time].where((part) => part.isNotEmpty).join(' · ');
  }

  Future<List<Map<String, Object?>>> recentSyncEvents({int limit = 50}) async {
    final db = await database;
    return db.query('sync_events', orderBy: 'id DESC', limit: limit);
  }

  Future<int> pendingCount() async {
    final db = await database;
    final rows = await db.rawQuery(
      'SELECT COUNT(1) AS count FROM pending_changes',
    );
    return (rows.first['count'] as int?) ?? 0;
  }

  Future<int> failedCount() async {
    final db = await database;
    final rows = await db.rawQuery(
      "SELECT COUNT(1) AS count FROM pending_changes WHERE COALESCE(error_text, '') <> ''",
    );
    return (rows.first['count'] as int?) ?? 0;
  }

  /// Applies push acknowledgements and retains failed items with their reason.
  Future<void> applyPushResult(
    Map<String, dynamic> result, {
    List<Map<String, Object?>>? sentBatch,
  }) async {
    final mappings = result['mappings'] as Map? ?? const {};
    final errors = result['errors'] as List? ?? const [];
    final db = await database;
    await db.transaction((txn) async {
      Map<String, Object?>? sentFor(String type, String id) {
        for (final sent in sentBatch ?? const <Map<String, Object?>>[]) {
          if (sent['entity_type'] == type && sent['local_id'] == id)
            return sent;
        }
        return null;
      }

      Future<Map<String, Object?>?> currentFor(String type, String id) async {
        final rows = await txn.query(
          'pending_changes',
          where: 'entity_type=? AND local_id=?',
          whereArgs: [type, id],
          limit: 1,
        );
        return rows.isEmpty ? null : rows.first;
      }

      Future<void> finishSent(Map<String, Object?>? sent) async {
        if (sent == null) return;
        await txn.delete(
          'in_flight_changes',
          where: 'entity_type=? AND local_id=? AND mutation_id=?',
          whereArgs: [
            sent['entity_type'],
            sent['local_id'],
            sent['mutation_id'],
          ],
        );
      }

      for (final error in errors.whereType<Map>()) {
        final rawType = error['type']?.toString() ?? '';
        final entityType = rawType == 'appointment'
            ? 'appointments'
            : rawType == 'break'
                ? 'breaks'
                : rawType;
        final type = _tableForType(entityType);
        final localId = error['local_id']?.toString();
        if (type == null || localId == null) continue;
        final sent = sentFor(entityType, localId);
        final current = await currentFor(entityType, localId);
        if (sentBatch != null && sent == null) continue;
        await finishSent(sent);
        if (sent != null && current?['mutation_id'] != sent['mutation_id']) {
          // A definite rejection of an unconfirmed create leaves nothing to delete.
          if (sent['action'] == 'create' &&
              current?['action'] == 'delete' &&
              current?['server_id'] == null &&
              const [
                400,
                403,
                409,
                422,
              ].contains(_asInt(error['status_code']))) {
            await txn.delete(
              '${type}_cache',
              where: 'local_id=?',
              whereArgs: [localId],
            );
            await txn.delete(
              'pending_changes',
              where: 'entity_type=? AND local_id=?',
              whereArgs: [entityType, localId],
            );
          }
          continue;
        }
        final context = await _scheduleEventLabel(txn, entityType, localId);
        final detail = error['detail']?.toString() ?? 'Помилка синхронізації';
        await txn.update(
          'pending_changes',
          {'error_text': detail},
          where: 'entity_type=? AND local_id=?',
          whereArgs: [entityType, localId],
        );
        await _insertSyncEvent(
          txn,
          eventType: 'failed',
          entityType: entityType,
          localId: localId,
          operationId: sent?['mutation_id']?.toString(),
          description: [
            context,
            detail,
          ].where((part) => part.isNotEmpty).join(' · '),
        );
      }
      for (final entry in mappings.entries) {
        final entityType = entry.key.toString();
        final table = _tableForType(entityType);
        if (table == null || entry.value is! List) continue;
        for (final mapping in (entry.value as List).whereType<Map>()) {
          final localId = mapping['local_id']?.toString();
          if (localId == null) continue;
          final serverId = _asInt(mapping['server_id']);
          final serverVersion = _asInt(mapping['server_version']);
          final sent = sentFor(entityType, localId);
          final current = await currentFor(entityType, localId);
          if (sentBatch != null && (sent == null || serverId == null)) continue;
          await finishSent(sent);
          if (sent != null && current == null) continue;
          if (sent != null && current?['mutation_id'] != sent['mutation_id']) {
            final newer = current!;
            final action = newer['action'];
            final expected = sent['action'] == 'create'
                ? 1
                : (_asInt(sent['base_version']) ?? 0) + 1;
            // Do not silently rebase on a different writer's newer version.
            final canRebase =
                serverVersion != null && serverVersion == expected;
            final data = jsonDecode(newer['data_json'] as String) as Map;
            data['version'] = expected;
            await txn.update(
              '${table}_cache',
              {'server_id': serverId, 'version': expected},
              where: 'local_id=?',
              whereArgs: [localId],
            );
            await txn.update(
              'pending_changes',
              {
                'server_id': serverId,
                'action': action == 'create' ? 'update' : action,
                'base_version': expected,
                'data_json': jsonEncode(data),
                if (!canRebase)
                  'error_text': 'Потрібно звірити версію із сервером',
              },
              where: 'entity_type=? AND local_id=?',
              whereArgs: [entityType, localId],
            );
            await _insertSyncEvent(
              txn,
              eventType: 'synced',
              entityType: entityType,
              localId: localId,
              operationId: sent['mutation_id']?.toString(),
              description:
                  'Сервер підтвердив попередню зміну; новіша лишилася в черзі',
            );
            continue;
          }
          final context = await _scheduleEventLabel(txn, entityType, localId);
          if (serverId != null) {
            await txn.update(
              '${table}_cache',
              {
                'server_id': serverId,
                if (serverVersion != null) 'version': serverVersion,
              },
              where: 'local_id=?',
              whereArgs: [localId],
            );
          }
          await txn.delete(
            'pending_changes',
            where: 'entity_type=? AND local_id=?',
            whereArgs: [entityType, localId],
          );
          await _insertSyncEvent(
            txn,
            eventType: 'synced',
            entityType: entityType,
            localId: localId,
            operationId: sent?['mutation_id']?.toString(),
            description: context.isEmpty
                ? 'Підтверджено сервером'
                : '$context · синхронізовано',
          );
        }
      }
    });
  }

  Future<void> setMeta(String key, String value) async {
    final db = await database;
    await db.insert(
        'sync_meta',
        {
          'key': key,
          'value': value,
        },
        conflictAlgorithm: ConflictAlgorithm.replace);
  }

  Future<String?> accountScope() => getMeta('account_scope');

  /// Keeps account data isolated and refuses to discard unsent edits on switch.
  Future<void> setAccountProfile(String role, int? masterId) async {
    final scope = role == 'master' ? 'master:${masterId ?? 0}' : 'admin';
    final db = await database;
    await db.transaction((txn) async {
      final rows = await txn.query(
        'sync_meta',
        columns: ['value'],
        where: 'key=?',
        whereArgs: ['account_scope'],
        limit: 1,
      );
      final previous = rows.isEmpty ? null : rows.first['value'] as String?;
      if (previous != null && previous != scope) {
        if (await _metaValue(txn, 'primary_phone_scope') != null) {
          throw StateError(
              'Основну базу телефона не можна замінити іншим профілем.');
        }
        final pending = await txn.rawQuery(
          'SELECT COUNT(1) AS count FROM pending_changes',
        );
        if ((pending.first['count'] as int? ?? 0) > 0) {
          throw StateError(
            'Спочатку синхронізуйте зміни профілю $previous або увійдіть у нього знову.',
          );
        }
        for (final table in [
          'appointments_cache',
          'breaks_cache',
          'clients_cache',
          'services_cache',
          'masters_cache',
        ]) {
          await txn.delete(table);
        }
        await txn.delete('in_flight_changes');
        await txn.delete(
          'sync_meta',
          where: 'key=?',
          whereArgs: ['last_sync_at'],
        );
      }
      await _putMeta(txn, 'account_scope', scope);
      await _putMeta(txn, 'account_role', role);
      await _putMeta(txn, 'account_master_id', masterId?.toString() ?? '');
    });
  }

  Future<Map<String, Object?>> accountProfile() async {
    final role = await getMeta('account_role');
    final master = await getMeta('account_master_id');
    return {'role': role ?? '', 'master_id': _asInt(master)};
  }

  Future<String?> getMeta(String key) async {
    final db = await database;
    final rows = await db.query(
      'sync_meta',
      columns: ['value'],
      where: 'key=?',
      whereArgs: [key],
      limit: 1,
    );
    return rows.isEmpty ? null : rows.first['value'] as String?;
  }

  Future<DateTime?> loadLastSyncAt() async {
    final value = await getMeta('last_sync_at');
    if (value == null || value.isEmpty) return null;
    return DateTime.tryParse(value);
  }

  Future<int> databaseSizeBytes() async {
    await database;
    final dbPath = _databasePath;
    if (dbPath == null) return 0;
    final file = File(dbPath);
    if (!await file.exists()) return 0;
    return file.length();
  }

  Future<void> close() async {
    await _database?.close();
    _database = null;
  }

  Future<int> countAppointments() => _countRows('appointments_cache');
  Future<int> countClients() => _countRows('clients_cache');
  Future<int> countBreaks() => _countRows('breaks_cache');

  Future<int> _countRows(String table) async {
    final db = await database;
    final rows = await db.rawQuery(
      'SELECT COUNT(1) as count FROM $table WHERE deleted_at IS NULL',
    );
    return (rows.first['count'] as int?) ?? 0;
  }

  Future<void> _createSchema(Database db, int version) async {
    await _createReferenceTables(db);
    await _createScheduleTables(db);
    await _createOutbox(db);
    await _createInFlight(db);
    await _createMeta(db);
    await _createSyncEvents(db);
  }

  Future<void> _upgradeSchema(
    Database db,
    int oldVersion,
    int newVersion,
  ) async {
    if (oldVersion < 2) {
      await db.execute(
        'ALTER TABLE services_cache ADD COLUMN duration_min INTEGER',
      );
      await db.execute(
        'ALTER TABLE services_cache ADD COLUMN price_cents INTEGER',
      );
      await db.execute(
        'ALTER TABLE appointments_cache RENAME TO appointments_cache_v1',
      );
      await db.execute('ALTER TABLE breaks_cache RENAME TO breaks_cache_v1');
      await _createScheduleTables(db);
      await db.execute('''
        INSERT INTO appointments_cache (
          local_id, server_id, uuid, master_id, client_id, client_name, phone,
          service, service_ids, appt_date, start_time, duration_min, notes,
          status, created_at, updated_at, deleted_at, version
        )
        SELECT COALESCE(NULLIF(uuid, ''), 'server:' || server_id), server_id, uuid,
          master_id, client_id, client_name, phone, service, '[]', appt_date,
          start_time, duration_min, notes, status, created_at, updated_at,
          deleted_at, COALESCE(version, 0)
        FROM appointments_cache_v1
      ''');
      await db.execute('''
        INSERT INTO breaks_cache (
          local_id, server_id, uuid, master_id, break_date, start_time,
          end_time, label, updated_at, deleted_at, version
        )
        SELECT COALESCE(NULLIF(uuid, ''), 'server:' || server_id), server_id,
          uuid, master_id, break_date, start_time, end_time, label, updated_at,
          deleted_at, COALESCE(version, 0)
        FROM breaks_cache_v1
      ''');
      await db.execute('DROP TABLE appointments_cache_v1');
      await db.execute('DROP TABLE breaks_cache_v1');
      await _createOutbox(db);
    }
    if (oldVersion < 3) await _createSyncEvents(db);
    if (oldVersion < 4) {
      await _createInFlight(db);
      if (oldVersion >= 3) {
        await db.execute(
          'ALTER TABLE sync_events ADD COLUMN operation_id TEXT',
        );
      }
    }
  }

  Future<void> _createSyncEvents(DatabaseExecutor db) async {
    await db.execute('''
      CREATE TABLE IF NOT EXISTS sync_events (
        id INTEGER PRIMARY KEY AUTOINCREMENT,
        event_type TEXT NOT NULL,
        entity_type TEXT,
        local_id TEXT,
        operation_id TEXT,
        description TEXT,
        created_at TEXT NOT NULL
      )
    ''');
  }

  Future<void> _createReferenceTables(Database db) async {
    await db.execute('''
      CREATE TABLE IF NOT EXISTS masters_cache (
        server_id INTEGER PRIMARY KEY, uuid TEXT, name TEXT, color TEXT,
        initials TEXT, updated_at TEXT, deleted_at TEXT, version INTEGER
      )
    ''');
    await db.execute('''
      CREATE TABLE IF NOT EXISTS services_cache (
        server_id INTEGER PRIMARY KEY, uuid TEXT, name TEXT, sort_order INTEGER,
        duration_min INTEGER, price_cents INTEGER, updated_at TEXT,
        deleted_at TEXT, version INTEGER
      )
    ''');
    await db.execute('''
      CREATE TABLE IF NOT EXISTS clients_cache (
        server_id INTEGER PRIMARY KEY, uuid TEXT, first_name TEXT,
        last_name TEXT, phone TEXT, birthday TEXT, telegram_chat_id TEXT,
        notes TEXT, created_at TEXT, updated_at TEXT, deleted_at TEXT,
        version INTEGER
      )
    ''');
  }

  Future<void> _createScheduleTables(DatabaseExecutor db) async {
    await db.execute('''
      CREATE TABLE IF NOT EXISTS appointments_cache (
        local_id TEXT PRIMARY KEY, server_id INTEGER UNIQUE, uuid TEXT,
        master_id INTEGER NOT NULL, client_id INTEGER, client_name TEXT NOT NULL,
        phone TEXT DEFAULT '', service TEXT NOT NULL, service_ids TEXT DEFAULT '[]',
        appt_date TEXT NOT NULL, start_time TEXT NOT NULL,
        duration_min INTEGER NOT NULL DEFAULT 60, notes TEXT DEFAULT '',
        status TEXT DEFAULT 'scheduled', created_at TEXT, updated_at TEXT,
        deleted_at TEXT, version INTEGER DEFAULT 0
      )
    ''');
    await db.execute('''
      CREATE TABLE IF NOT EXISTS breaks_cache (
        local_id TEXT PRIMARY KEY, server_id INTEGER UNIQUE, uuid TEXT,
        master_id INTEGER NOT NULL, break_date TEXT NOT NULL,
        start_time TEXT NOT NULL, end_time TEXT NOT NULL, label TEXT,
        updated_at TEXT, deleted_at TEXT, version INTEGER DEFAULT 0
      )
    ''');
    await db.execute(
      'CREATE INDEX IF NOT EXISTS idx_appointments_date ON appointments_cache(appt_date, start_time)',
    );
    await db.execute(
      'CREATE INDEX IF NOT EXISTS idx_breaks_date ON breaks_cache(break_date, start_time)',
    );
  }

  Future<void> _createOutbox(DatabaseExecutor db) async {
    await db.execute('''
      CREATE TABLE IF NOT EXISTS pending_changes (
        id INTEGER PRIMARY KEY AUTOINCREMENT,
        entity_type TEXT NOT NULL,
        local_id TEXT NOT NULL,
        server_id INTEGER,
        action TEXT NOT NULL,
        mutation_id TEXT NOT NULL,
        base_version INTEGER,
        data_json TEXT NOT NULL,
        error_text TEXT,
        remote_json TEXT,
        created_at TEXT NOT NULL,
        UNIQUE(entity_type, local_id)
      )
    ''');
  }

  Future<void> _createInFlight(DatabaseExecutor db) async {
    await db.execute("""
      CREATE TABLE IF NOT EXISTS in_flight_changes (
        entity_type TEXT NOT NULL, local_id TEXT NOT NULL, server_id INTEGER,
        action TEXT NOT NULL, mutation_id TEXT NOT NULL, base_version INTEGER,
        data_json TEXT NOT NULL, created_at TEXT NOT NULL,
        PRIMARY KEY(entity_type, local_id)
      )
    """);
  }

  Future<void> _createMeta(DatabaseExecutor db) async {
    await db.execute('''
      CREATE TABLE IF NOT EXISTS sync_meta (key TEXT PRIMARY KEY, value TEXT)
    ''');
  }

  Future<void> _putMeta(DatabaseExecutor db, String key, String value) async {
    await db.insert(
        'sync_meta',
        {
          'key': key,
          'value': value,
        },
        conflictAlgorithm: ConflictAlgorithm.replace);
  }

  Future<void> _upsertReferenceRows(
    DatabaseExecutor db,
    String table,
    dynamic input, {
    bool updateExisting = true,
  }) async {
    final ownedKeys = <String>{};
    if (table == 'clients_cache') {
      final locals = await db.query(table,
          columns: ['uuid', 'phone'], where: 'server_id < 0');
      for (final local in locals) {
        final parts = local['uuid']?.toString().split(':') ?? const [];
        if (parts.length == 3 && parts.first == 'phone') {
          final hash = sha256.convert(
              utf8.encode('salon-series-client:v1:${parts[1]}:${parts[2]}'));
          ownedKeys.add('salon-series-client:$hash');
        }
        final phone = _phoneKey(local['phone']);
        if (phone.isNotEmpty) ownedKeys.add('tel:$phone');
      }
    }
    for (final row in (input as List? ?? const []).whereType<Map>()) {
      final mapped = _mapReferenceRow(table, row);
      if (mapped['server_id'] == null) continue;
      if (table == 'clients_cache' &&
          (ownedKeys.contains(row['uuid']) ||
              ownedKeys.contains('tel:${_phoneKey(row['phone'])}'))) {
        continue;
      }
      await db.insert(
        table,
        mapped,
        conflictAlgorithm: updateExisting
            ? ConflictAlgorithm.replace
            : ConflictAlgorithm.ignore,
      );
    }
  }

  Future<void> _applyRemoteRows(
    DatabaseExecutor db,
    String type,
    dynamic input, {
    required bool protectPrimary,
    required bool updateExisting,
  }) async {
    final table = _tableForType(type);
    if (table == null) return;
    for (final row in (input as List? ?? const []).whereType<Map>()) {
      final serverId = _asInt(row['id']);
      if (serverId == null) continue;
      final localId = (row['uuid']?.toString().trim().isNotEmpty ?? false)
          ? row['uuid'].toString()
          : 'server:$serverId';
      final pending = await db.query(
        'pending_changes',
        columns: ['id', 'mutation_id', 'base_version'],
        where:
            "entity_type=? AND (local_id=? OR (?='appointments' AND server_id=?))",
        whereArgs: [type, localId, type, serverId],
        limit: 2,
      );
      if (pending.isNotEmpty) {
        if (pending.length != 1) continue;
        final remoteVersion = _asInt(row['version']) ?? 0;
        final baseVersion = _asInt(pending.first['base_version']) ?? 0;
        final mutationId = pending.first['mutation_id']?.toString() ?? '';
        final remoteMutationId = row['last_mutation_id']?.toString() ?? '';
        if (remoteVersion != baseVersion && remoteMutationId != mutationId) {
          await db.update(
            'pending_changes',
            {
              'error_text': 'Запис змінено на іншому пристрої',
              'remote_json': jsonEncode(row),
            },
            where: 'id=?',
            whereArgs: [pending.first['id']],
          );
        }
        continue;
      }
      if (protectPrimary) continue;
      if (!updateExisting) {
        if (row['deleted_at'] != null) continue;
        final existing = await db.query(
          '${table}_cache',
          columns: ['local_id'],
          where: 'server_id=? OR local_id=?',
          whereArgs: [serverId, localId],
          limit: 1,
        );
        if (existing.isNotEmpty) continue;
      }
      await db.insert(
        '${table}_cache',
        _mapScheduleRow(type, row, localId),
        conflictAlgorithm: ConflictAlgorithm.replace,
      );
    }
  }

  Map<String, Object?> _mapReferenceRow(
    String table,
    Map<dynamic, dynamic> row,
  ) {
    final id = _asInt(row['id']);
    switch (table) {
      case 'masters_cache':
        return {
          'server_id': id,
          'uuid': row['uuid'],
          'name': row['name'],
          'color': row['color'],
          'initials': row['initials'],
          'updated_at': row['updated_at'],
          'deleted_at': row['deleted_at'],
          'version': _asInt(row['version']),
        };
      case 'services_cache':
        return {
          'server_id': id,
          'uuid': row['uuid'],
          'name': row['name'],
          'sort_order': _asInt(row['sort_order']),
          'duration_min': _asInt(row['duration_min']),
          'price_cents': _asInt(row['price_cents']),
          'updated_at': row['updated_at'],
          'deleted_at': row['deleted_at'],
          'version': _asInt(row['version']),
        };
      case 'clients_cache':
        return {
          'server_id': id,
          'uuid': row['uuid'],
          'first_name': row['first_name'],
          'last_name': row['last_name'],
          'phone': row['phone'],
          'birthday': row['birthday'],
          'telegram_chat_id': row['telegram_chat_id'],
          'notes': row['notes'],
          'created_at': row['created_at'],
          'updated_at': row['updated_at'],
          'deleted_at': row['deleted_at'],
          'version': _asInt(row['version']),
        };
      default:
        return {'server_id': id};
    }
  }

  Map<String, Object?> _mapScheduleRow(
    String type,
    Map<dynamic, dynamic> row,
    String localId,
  ) {
    final id = _asInt(row['id']);
    if (type == 'appointments') {
      final serviceIds = row['service_ids'] as List? ??
          (row['services'] as List? ?? const [])
              .whereType<Map>()
              .map((service) => service['service_id'] ?? service['id'])
              .where((value) => value != null)
              .toList();
      return {
        'local_id': localId,
        'server_id': id,
        'uuid': row['uuid'],
        'master_id': _asInt(row['master_id']),
        'client_id': _asInt(row['client_id']),
        'client_name': row['client_name'] ?? '',
        'phone': row['phone'] ?? '',
        'service': row['service'] ?? '',
        'service_ids': jsonEncode(
          serviceIds.map(_asInt).whereType<int>().toList(),
        ),
        'appt_date': row['appt_date'],
        'start_time': row['start_time'],
        'duration_min': _asInt(row['duration_min']) ?? 60,
        'notes': row['notes'] ?? '',
        'status': row['status'] ?? 'scheduled',
        'created_at': row['created_at'],
        'updated_at': row['updated_at'],
        'deleted_at': row['deleted_at'],
        'version': _asInt(row['version']) ?? 0,
      };
    }
    return {
      'local_id': localId,
      'server_id': id,
      'uuid': row['uuid'],
      'master_id': _asInt(row['master_id']),
      'break_date': row['break_date'],
      'start_time': row['start_time'],
      'end_time': row['end_time'],
      'label': row['label'] ?? 'Зайнято',
      'updated_at': row['updated_at'],
      'deleted_at': row['deleted_at'],
      'version': _asInt(row['version']) ?? 0,
    };
  }

  Future<(int?, int?)> _knownServerBooking(
    DatabaseExecutor db,
    String table,
    String localId,
  ) async {
    final rows = await db.query(
      table,
      columns: ['server_id', 'version'],
      where: 'local_id=?',
      whereArgs: [localId],
      limit: 1,
    );
    if (rows.isEmpty) return (null, null);
    return (_asInt(rows.first['server_id']), _asInt(rows.first['version']));
  }

  Future<void> _putPending(
    DatabaseExecutor txn, {
    required String entityType,
    required String localId,
    required int? serverId,
    required String action,
    required String mutationId,
    required int? baseVersion,
    required Map<String, Object?> data,
  }) async {
    await txn.insert(
        'pending_changes',
        {
          'entity_type': entityType,
          'local_id': localId,
          'server_id': serverId,
          'action': action,
          'mutation_id': mutationId,
          'base_version': baseVersion,
          'data_json': jsonEncode(data),
          'error_text': null,
          'remote_json': null,
          'created_at': DateTime.now().toUtc().toIso8601String(),
        },
        conflictAlgorithm: ConflictAlgorithm.replace);
  }

  String? _tableForType(String type) {
    switch (type) {
      case 'appointments':
        return 'appointments';
      case 'breaks':
        return 'breaks';
      default:
        return null;
    }
  }

  String _phoneKey(Object? raw) {
    final digits = (raw?.toString() ?? '').replaceAll(RegExp(r'[^0-9]'), '');
    if (digits.length == 10 && digits.startsWith('0')) return '38$digits';
    return digits;
  }

  int? _asInt(Object? value) {
    if (value == null || value == '') return null;
    if (value is int) return value;
    return int.tryParse(value.toString());
  }
}
