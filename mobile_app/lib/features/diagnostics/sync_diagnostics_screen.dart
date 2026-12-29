import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import '../../core/db/phone_snapshot.dart';
import 'package:intl/intl.dart';
import 'package:package_info_plus/package_info_plus.dart';

import '../../core/db/local_database.dart';
import '../../core/sync/sync_service.dart';
import '../../core/sync/sync_status.dart';

class SyncDiagnosticsScreen extends StatefulWidget {
  const SyncDiagnosticsScreen({required this.syncService, super.key});

  final SyncService syncService;

  @override
  State<SyncDiagnosticsScreen> createState() => _SyncDiagnosticsScreenState();
}

class _SyncDiagnosticsScreenState extends State<SyncDiagnosticsScreen> {
  String _appVersion = 'unknown';
  int _dbSizeBytes = 0;
  int _appointmentsCount = 0;
  int _clientsCount = 0;
  int _breaksCount = 0;
  int _pendingCount = 0;
  int _failedCount = 0;
  bool _busy = false;
  String _result = '';

  Future<void> _protect({required bool exportCopy}) async {
    if (_busy) return;
    setState(() {
      _busy = true;
      _result = '';
    });
    try {
      if (!exportCopy) {
        _result = await widget.syncService.checkMirror();
        await _reload();
        return;
      }
      final form = GlobalKey<FormState>();
      var password = '';
      final confirmed = await showDialog<bool>(
        context: context,
        builder: (dialog) => AlertDialog(
          title: const Text('Зашифрована копія'),
          content: SingleChildScrollView(child: Form(key:form,child:Column(
            mainAxisSize: MainAxisSize.min,
            children:[
              const Text('Збережіть пароль окремо. Без нього копію не відновити. Виберіть приватну папку поза телефоном.'),
              TextFormField(obscureText:true, autocorrect:false, enableSuggestions:false,
                decoration:const InputDecoration(labelText:'Пароль від 12 символів'),
                onChanged:(v)=>password=v,
                validator:(v)=>password.trim().length < 12 ? 'Мінімум 12 символів' : null),
              TextFormField(obscureText:true, autocorrect:false, enableSuggestions:false,
                decoration:const InputDecoration(labelText:'Повторіть пароль'),
                validator:(v)=>v != password ? 'Паролі різні' : null),
            ],
          ))),
          actions:[
            TextButton(onPressed:()=>Navigator.pop(dialog,false),child:const Text('Скасувати')),
            FilledButton(onPressed:(){
              if (form.currentState!.validate()) Navigator.pop(dialog,true);
            },child:const Text('Вибрати папку')),
          ],
        ),
      );
      if (confirmed != true || !mounted) return;
      final snapshot = await widget.syncService.database.capturePhone();
      final outcome = await const MethodChannel('salon_board/updates').invokeMethod<String>(
        'exportBackup',{'password':password,'data':utf8.encode(jsonEncode(snapshot))});
      _result = switch(outcome) {
        'verified' => 'Файл копії збережено та прочитано повторно',
        'cancelled' => 'Збереження скасовано',
        _ => 'Копію не підтверджено. Спробуйте іншу папку',
      };
    } catch (_) {
      _result = 'Не вдалося завершити операцію. Дані телефона не змінено';
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }
  List<Map<String, Object?>> _failedChanges = const [];
  List<Map<String, Object?>> _recentEvents = const [];

  @override
  void initState() {
    super.initState();
    widget.syncService.status.addListener(_reload);
    _reload();
  }

  @override
  void dispose() {
    widget.syncService.status.removeListener(_reload);
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(title: const Text('Діагностика синхронізації')),
      body: ValueListenableBuilder<SyncStatus>(
        valueListenable: widget.syncService.status,
        builder: (context, status, _) {
          final lastSync = status.lastSyncAt == null
              ? 'Ще не було'
              : DateFormat('dd.MM.yyyy HH:mm:ss')
                  .format(status.lastSyncAt!.toLocal());
          return ListView(
            padding: const EdgeInsets.all(16),
            children: [
              _DiagnosticTile(
                label: 'Мережа',
                value: status.isOnline ? 'Є підключення' : 'Офлайн',
              ),
              _DiagnosticTile(label: 'Остання синхронізація', value: lastSync),
              _DiagnosticTile(label: 'Версія застосунку', value: _appVersion),
              OutlinedButton(onPressed:_busy || status.isSyncing ? null : ()=>_protect(exportCopy:false),
                  child:const Text('Звірити телефон із хмарою')),
              OutlinedButton(onPressed:_busy ? null : ()=>_protect(exportCopy:true),
                  child:const Text('Зберегти копію телефона')),
              if (_busy) const LinearProgressIndicator(),
              if (_result.isNotEmpty) Text(_result),
              _DiagnosticTile(
                label: 'Розмір локальної бази',
                value: _formatBytes(_dbSizeBytes),
              ),
              _DiagnosticTile(
                label: 'Записів у базі',
                value: _appointmentsCount.toString(),
              ),
              _DiagnosticTile(
                label: 'Клієнтів у базі',
                value: _clientsCount.toString(),
              ),
              _DiagnosticTile(
                label: 'Блокувань у базі',
                value: _breaksCount.toString(),
              ),
              _DiagnosticTile(
                label: 'Очікує відправлення',
                value: '$_pendingCount',
              ),
              _DiagnosticTile(
                label: 'Помилок синхронізації',
                value: '$_failedCount',
              ),
              if (status.error != null)
                _DiagnosticTile(label: 'Остання помилка', value: status.error!),
              if (_failedChanges.isNotEmpty) ...[
                const SizedBox(height: 12),
                Text(
                  'Зміни, що потребують уваги',
                  style: Theme.of(context).textTheme.titleMedium,
                ),
                for (final change in _failedChanges)
                  Card(
                    child: ListTile(
                      leading: const Icon(Icons.error_outline),
                      title: Text(_entityName(change['entity_type'])),
                      subtitle: Text(_changeDescription(change)),
                      isThreeLine: true,
                      onTap: !status.isSyncing && _canCompare(change)
                          ? () => _compare(change)
                          : null,
                      trailing: _canCompare(change)
                          ? const Icon(Icons.chevron_right)
                          : null,
                    ),
                  ),
                if (_failedChanges.any((item) =>
                    item['remote_json'] == null && !_versionConflict(item)))
                  OutlinedButton.icon(
                    onPressed: status.isSyncing
                        ? null
                        : () async {
                            await widget.syncService.retryFailedChanges();
                            await _reload();
                          },
                    icon: const Icon(Icons.refresh),
                    label: const Text('Повторити невдалі зміни'),
                  ),
              ],
              const SizedBox(height: 12),
              Text(
                'Останні події',
                style: Theme.of(context).textTheme.titleMedium,
              ),
              if (_recentEvents.isEmpty)
                const ListTile(title: Text('Подій ще немає'))
              else
                for (final event in _recentEvents)
                  ListTile(
                    dense: true,
                    leading: Icon(_eventIcon(event['event_type'])),
                    title: Text(event['description']?.toString() ?? 'Подія'),
                    subtitle: Text(
                      [
                        _entityName(event['entity_type']),
                        _formatEventTime(event['created_at']),
                        if (event['operation_id'] != null)
                          'Код: ${event['operation_id'].toString().split('-').first}',
                      ].join(' · '),
                    ),
                  ),
              const SizedBox(height: 16),
              FilledButton.icon(
                onPressed: status.isSyncing
                    ? null
                    : () async {
                        await widget.syncService.syncNow();
                        await _reload();
                      },
                icon: const Icon(Icons.sync),
                label: Text(
                  status.isSyncing ? 'Синхронізуємо…' : 'Синхронізувати зараз',
                ),
              ),
            ],
          );
        },
      ),
    );
  }

  Future<void> _reload() async {
    final packageInfo = await PackageInfo.fromPlatform();
    final db = widget.syncService.database;
    final dbSize = await db.databaseSizeBytes();
    final appointments = await db.countAppointments();
    final clients = await db.countClients();
    final breaks = await db.countBreaks();
    final pending = await db.pendingCount();
    final failed = await db.failedCount();
    final failedChanges = await db.failedChanges();
    final recentEvents = await db.recentSyncEvents(limit: 30);

    if (!mounted) return;
    setState(() {
      _appVersion = '${packageInfo.version}+${packageInfo.buildNumber}';
      _dbSizeBytes = dbSize;
      _appointmentsCount = appointments;
      _clientsCount = clients;
      _breaksCount = breaks;
      _pendingCount = pending;
      _failedCount = failed;
      _failedChanges = failedChanges;
      _recentEvents = recentEvents;
    });
  }

  bool _versionConflict(Map<String, Object?> change) =>
      change['entity_type'] == 'appointments' &&
      change['error_text'] == LocalDatabase.appointmentVersionConflict;

  bool _canCompare(Map<String, Object?> change) =>
      change['entity_type'] == 'appointments' && change['remote_json'] != null;

  String _changeDescription(Map<String, Object?> change) {
    if (_canCompare(change)) {
      return 'Є дві версії запису. Натисніть, щоб порівняти.';
    }
    if (_versionConflict(change)) {
      return 'Чекаємо версію з сервера. Правка лишається на телефоні.';
    }
    if (change['remote_json'] != null) {
      return 'Потрібно звірити версії в календарі.';
    }
    return '${change['error_text'] ?? 'Помилка синхронізації'}\nМожна повторити';
  }

  Future<void> _compare(Map<String, Object?> change) async {
    final local = jsonDecode(change['data_json'] as String) as Map;
    final cloud = jsonDecode(change['remote_json'] as String) as Map;
    final removed = cloud['deleted_at'] != null && cloud['deleted_at'] != '';
    String detail(Map row) {
      String val(String key) => row[key]?.toString() ?? '';
      return [
        [val('appt_date'), val('start_time')]
            .where((s) => s.isNotEmpty)
            .join(' · '),
        val('client_name'),
        val('phone'),
        val('service'),
        switch (val('status')) {
          'scheduled' => 'Заплановано',
          'confirmed' => 'Підтверджено',
          'completed' => 'Завершено',
          'cancelled' => 'Скасовано',
          'no_show' => 'Не прийшли',
          _ => '',
        },
        if (val('duration_min').isNotEmpty) '${val('duration_min')} хв',
        val('notes'),
      ].where((s) => s.isNotEmpty).join('\n');
    }

    final decision = await showDialog<String>(
      context: context,
      builder: (context) => AlertDialog(
        title: const Text('Дві версії запису'),
        content: SingleChildScrollView(
          child: Text(
            'На телефоні${change['action'] == 'delete' ? ' (видалення)' : ''}:\n${detail(local)}\n\n'
            'На сервері:\n${removed ? 'Запис видалено' : detail(cloud)}',
          ),
        ),
        actions: [
          TextButton(
              onPressed: () => Navigator.pop(context),
              child: const Text('Пізніше')),
          TextButton(
              onPressed: () => Navigator.pop(context, 'server'),
              child: const Text('Взяти з сервера')),
          if (!removed)
            FilledButton(
                onPressed: () => Navigator.pop(context, 'local'),
                child: Text(change['action'] == 'delete'
                    ? 'Підтвердити видалення'
                    : 'Залишити правку телефона')),
        ],
      ),
    );
    if (!mounted || decision == null) return;
    final localId = change['local_id'] as String;
    final service = widget.syncService;
    // Check both versions inside the SQLite transaction that applies the choice.
    final expectedRemote = change['remote_json'] as String;
    final expectedMutation = change['mutation_id']?.toString();
    if (decision == 'server') {
      await service.database.useServerAppointment(localId,
          expectedRemote: expectedRemote, expectedMutation: expectedMutation);
    } else {
      await service.database.keepLocalAppointment(localId,
          expectedRemote: expectedRemote, expectedMutation: expectedMutation);
    }
    await service.hydrate();
    if (decision == 'local') await service.syncNow();
    await _reload();
  }

  String _entityName(Object? value) => switch (value?.toString()) {
        'appointments' => 'Запис клієнта',
        'breaks' => 'Блокування часу',
        _ => 'Загальна синхронізація',
      };

  IconData _eventIcon(Object? value) => switch (value?.toString()) {
        'synced' => Icons.cloud_done_outlined,
        'sync_completed' => Icons.sync,
        'failed' || 'sync_error' => Icons.cloud_off_outlined,
        'retry' => Icons.refresh,
        _ => Icons.save_outlined,
      };

  String _formatEventTime(Object? value) {
    final date = DateTime.tryParse(value?.toString() ?? '');
    return date == null
        ? 'час невідомий'
        : DateFormat('dd.MM HH:mm:ss').format(date.toLocal());
  }

  String _formatBytes(int bytes) {
    if (bytes < 1024) return '$bytes B';
    final kb = bytes / 1024;
    if (kb < 1024) return '${kb.toStringAsFixed(1)} KB';
    final mb = kb / 1024;
    return '${mb.toStringAsFixed(2)} MB';
  }
}

class _DiagnosticTile extends StatelessWidget {
  const _DiagnosticTile({required this.label, required this.value});

  final String label;
  final String value;

  @override
  Widget build(BuildContext context) {
    return Card(
      child: ListTile(title: Text(label), subtitle: Text(value)),
    );
  }
}
