import 'dart:convert';
import 'package:crypto/crypto.dart';
import 'local_database.dart';

/// Consistent logical copy including unacknowledged deliveries, without cookies.
extension PhoneSnapshot on LocalDatabase {
  Future<Map<String, Object?>> capturePhone() async {
    final db = await database;
    return db.transaction((txn) async {
      final tables = <String, Object?>{};
      for (final name in [
        'sync_meta','masters_cache','services_cache','clients_cache',
        'appointments_cache','breaks_cache','pending_changes',
        'in_flight_changes','sync_events'
      ]) {
        tables[name] = await txn.query(name);
      }
      return {
        'format': 1,
        'created': DateTime.now().toUtc().toIso8601String(),
        'version': (await txn.rawQuery('PRAGMA user_version')).single.values.first,
        'schema': await txn.rawQuery(
          "SELECT sql FROM sqlite_master WHERE type IN ('table','index') "
          "AND sql IS NOT NULL AND tbl_name IN (${List.filled(tables.length, '?').join(',')}) "
          "ORDER BY type DESC", tables.keys.toList()),
        'tables': tables,
      };
    });
  }
}

String _phone(Object? value) {
  var n = (value ?? '').toString().replaceAll(RegExp('[^0-9]'), '');
  if (n.length == 14 && n.startsWith('00380')) n = n.substring(2);
  if (n.length == 11 && n.startsWith('80')) return '3$n';
  if (n.length == 10 && n.startsWith('0')) return '38$n';
  return n.length == 9 ? '380$n' : n;
}

/// Compares live rows only. A local client may still have a negative ID.
/// Neither side is modified and no client details are returned.
String comparePhone(Map snapshot, Map remote) {
  final tables = snapshot['tables'] as Map;
  final meta = {for (final row in tables['sync_meta'] as List) row['key']: row['value']};
  if (meta['replica_phone'] == 'yes' || meta['account_role'] != 'master' ||
      !(remote['masters'] as List).any((m) => m['id'].toString() == meta['account_master_id'])) {
    throw StateError('Profile mismatch');
  }
  final summary = <String>[];
  final links = <String,String>{};
  const fields = {
    'clients':['first_name','last_name','phone','birthday','notes'],
    'appointments':['master_id','client_id','client_name','phone','appt_date','start_time','duration_min','service','service_ids','notes','status'],
    'breaks':['master_id','break_date','start_time','end_time','label']
  };
  const names = {'clients':'Клієнти','appointments':'Записи','breaks':'Блокування'};
  for (final group in fields.keys) {
    final rows = (remote[group] as List).cast<Map>().where((r) => (r['deleted_at'] ?? '') == '').toList();
    final byId = {for (final r in rows) r['id'].toString():r};
    final remaining = byId.keys.toSet();
    var missing = 0, changed = 0;
    for (final local in (tables['${group}_cache'] as List).cast<Map>()) {
      if ((local['deleted_at'] ?? '') != '') continue;
      final id = local['server_id'].toString();
      var other = byId[id];
      final provisional = group == 'clients' && id.startsWith('-');
      if (provisional) {
        final ref = local['uuid'].toString().split(':');
        final digest = sha256.convert(utf8.encode('salon-series-client:v1:${ref[1]}:${ref[2]}'));
        final phone = _phone(local['phone']);
        final matches = rows.where((r) => r['uuid'] == 'salon-series-client:$digest' ||
            (phone.isNotEmpty && _phone(r['phone']) == phone)).toList();
        if (matches.length == 1) other = matches.single;
      }
      if (other == null || !remaining.remove(other['id'].toString())) {
        missing++;
        continue;
      }
      final matched = other;
      if (group == 'clients') links[id] = matched['id'].toString();
      String value(Map row, String field) {
        final raw = row[field];
        if (field == 'phone') return _phone(raw);
        if (field == 'service_ids') return jsonEncode(raw is String ? jsonDecode(raw) : raw ?? []);
        if (field == 'client_id' && identical(row,local)) return links['$raw'] ?? (raw ?? '').toString();
        return (raw ?? '').toString().trim();
      }
      if ([...fields[group]!,if (!provisional) ...['version','uuid']]
          .any((key) => value(local,key) != value(matched,key))) changed++;
    }
    summary.add('${names[group]} — $missing / ${remaining.length} / $changed');
  }
  return 'Лише телефон / лише хмара / різняться\n${summary.join('\n')}';
}
