import 'package:flutter/material.dart';
import 'package:intl/intl.dart';
import 'package:package_info_plus/package_info_plus.dart';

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
                      subtitle: Text(
                        '${change['error_text'] ?? 'Помилка синхронізації'}\n'
                        '${change['remote_json'] == null ? 'Можна повторити' : 'Потрібно вирішити конфлікт у календарі'}',
                      ),
                      isThreeLine: true,
                    ),
                  ),
                if (_failedChanges.any((item) => item['remote_json'] == null))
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
