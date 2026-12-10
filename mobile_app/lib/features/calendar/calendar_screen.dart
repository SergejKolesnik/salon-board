import 'dart:async';

import 'package:flutter/material.dart';
import 'package:intl/intl.dart';

import '../../core/sync/sync_service.dart';
import '../diagnostics/sync_diagnostics_screen.dart';
import 'appointment_editor.dart';
import 'break_editor.dart';
import 'calendar_models.dart';
import 'local_calendar_grid.dart';

class CalendarScreen extends StatefulWidget {
  const CalendarScreen({
    required this.syncService,
    this.onCheckForUpdate,
    this.updateMenuLabel = 'Перевірити оновлення',
    super.key,
  });

  final SyncService syncService;
  final VoidCallback? onCheckForUpdate;
  final String updateMenuLabel;

  @override
  State<CalendarScreen> createState() => _CalendarScreenState();
}

class _CalendarScreenState extends State<CalendarScreen>
    with WidgetsBindingObserver {
  static const _loadedDays = 14;
  late DateTime _weekStart;
  late DateTime _visibleStart;
  int _visibleDays = 3;
  CachedSchedule _schedule = CachedSchedule(appointments: [], breaks: []);
  List<Map<String, Object?>> _masters = const [];
  bool _isLoadingCache = true;
  int _cacheRequest = 0;
  bool _isAdmin = false;
  bool _primaryPhone = false;
  bool _replicaPhone = false;
  int? _masterId;
  int _lastSyncRevision = 0;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    _weekStart = _startOfDay(DateTime.now());
    _visibleStart = _weekStart;
    widget.syncService.status.addListener(_onSyncStatusChanged);
    _loadProfileAndCache();
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    widget.syncService.status.removeListener(_onSyncStatusChanged);
    super.dispose();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.resumed) {
      unawaited(widget.syncService.syncNow());
    }
  }

  Future<void> _loadProfileAndCache() async {
    final profile = await widget.syncService.accountProfile();
    final masters = await widget.syncService.database.loadMasters();
    final primary = await widget.syncService.database.isPrimaryPhone();
    final replica = await widget.syncService.database.isReplicaPhone();
    if (!mounted) return;
    setState(() {
      _isAdmin = profile['role'] == 'admin';
      _primaryPhone = primary;
      _replicaPhone = replica;
      _masterId = (profile['master_id'] as int?) ??
          (masters.isNotEmpty ? masters.first['server_id'] as int? : null);
      _masters = masters;
    });
    await _reloadCache();
  }

  Future<void> _reloadCache() async {
    final request = ++_cacheRequest;
    final start = _weekStart;
    final schedule = await widget.syncService.database.loadSchedule(
      start,
      addCalendarDays(start, _loadedDays - 1),
    );
    if (!mounted || request != _cacheRequest) return;
    setState(() {
      _schedule = schedule;
      _isLoadingCache = false;
    });
  }

  void _onSyncStatusChanged() {
    if (!mounted) return;
    final revision = widget.syncService.status.value.syncRevision;
    if (revision == _lastSyncRevision) return;
    _lastSyncRevision = revision;
    unawaited(_reloadCache());
    unawaited(_reloadMasters());
  }

  Future<void> _reloadMasters() async {
    final masters = await widget.syncService.database.loadMasters();
    if (!mounted) return;
    setState(() {
      _masters = masters;
      if (_masterId == null && masters.isNotEmpty) {
        _masterId = masters.first['server_id'] as int?;
      }
    });
  }

  @override
  Widget build(BuildContext context) {
    final appointments = _schedule.appointments
        .where(
          (item) => _masterId == null ? _isAdmin : item.masterId == _masterId,
        )
        .toList();
    final breaks = _schedule.breaks
        .where(
          (item) => _masterId == null ? _isAdmin : item.masterId == _masterId,
        )
        .toList();
    final today = _startOfDay(DateTime.now());
    return Scaffold(
      backgroundColor: calendarBackground,
      appBar: AppBar(
        toolbarHeight: 44,
        backgroundColor: calendarSurface,
        title: const Text(
          'Body Balance',
          style: TextStyle(
            fontSize: 18,
            color: calendarAccent,
            fontWeight: FontWeight.w800,
          ),
        ),
        actions: [
          IconButton(
            tooltip: 'Зайнятий час',
            onPressed: _addBreak,
            icon: const Icon(Icons.event_busy_outlined),
          ),
          PopupMenuButton<String>(
            tooltip: 'Меню календаря',
            onSelected: (choice) {
              if (choice == 'diagnostics') {
                Navigator.of(context).push(
                  MaterialPageRoute(
                    builder: (_) =>
                        SyncDiagnosticsScreen(syncService: widget.syncService),
                  ),
                );
              } else if (choice == 'primary') {
                unawaited(_enablePrimaryPhone());
              } else if (choice == 'replica') {
                unawaited(_enableReplicaPhone());
              } else if (choice == 'update') {
                widget.onCheckForUpdate?.call();
              }
            },
            itemBuilder: (_) => [
              PopupMenuItem(
                value: 'primary',
                enabled: !_primaryPhone,
                child: Text(_primaryPhone
                    ? 'Це основний телефон'
                    : 'Зробити цей телефон основним'),
              ),
              if (!_primaryPhone && !_replicaPhone)
                const PopupMenuItem(
                  value: 'replica',
                  child: Text('Це додатковий телефон'),
                ),
              const PopupMenuItem(
                value: 'diagnostics',
                child: Text('Діагностика синхронізації'),
              ),
              if (widget.onCheckForUpdate != null)
                PopupMenuItem(
                  value: 'update',
                  child: Text(widget.updateMenuLabel),
                ),
            ],
          ),
        ],
      ),
      body: SafeArea(
        top: false,
        bottom: false,
        child: Column(
          children: [
            _buildCalendarControls(today),
            Expanded(
              child: _isLoadingCache
                  ? const Center(child: CircularProgressIndicator())
                  : LocalCalendarGrid(
                      key: ValueKey(_weekStart),
                      start: _weekStart,
                      today: today,
                      dayCount: _loadedDays,
                      visibleDays: _visibleDays,
                      appointments: appointments,
                      breaks: breaks,
                      onVisibleDay: (date) {
                        if (mounted && date != _visibleStart) {
                          setState(() => _visibleStart = date);
                        }
                      },
                      onSlotTap: (date, time) =>
                          _addAppointment(date: date, time: time),
                      onAppointmentTap: _showAppointmentActions,
                      onBreakTap: _showBreakActions,
                    ),
            ),
          ],
        ),
      ),
      floatingActionButton: FloatingActionButton(
        shape: const CircleBorder(),
        tooltip: 'Новий запис',
        backgroundColor: calendarAccent,
        foregroundColor: calendarBackground,
        onPressed: _addAppointment,
        child: const Icon(Icons.add, size: 30),
      ),
    );
  }

  Widget _buildCalendarControls(DateTime today) {
    final last = addCalendarDays(_visibleStart, _visibleDays - 1);
    final label = _visibleDays == 1
        ? _formatDate(_visibleStart)
        : '${_formatDate(_visibleStart)} – ${_formatDate(last)}';
    return Material(
      color: calendarSurface,
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 4, vertical: 3),
        child: Row(
          children: [
            IconButton(
              tooltip: 'Попередній тиждень',
              onPressed: () => _jumpTo(addCalendarDays(_visibleStart, -7)),
              icon: const Icon(Icons.chevron_left),
            ),
            Expanded(
              child: TextButton(
                key: const ValueKey('calendar-date-picker'),
                onPressed: _pickCalendarDate,
                child: Text(
                  label,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                ),
              ),
            ),
            IconButton(
              tooltip: 'Наступний тиждень',
              onPressed: () => _jumpTo(addCalendarDays(_visibleStart, 7)),
              icon: const Icon(Icons.chevron_right),
            ),
            IconButton(
              tooltip: 'Сьогодні',
              onPressed: () => _jumpTo(today),
              icon: const Icon(Icons.today_outlined),
            ),
            for (final count in [1, 3])
              ChoiceChip(
                key: ValueKey('calendar-$count-day-mode'),
                label: Text('${count}д'),
                selected: count == _visibleDays,
                showCheckmark: false,
                selectedColor: const Color(0xff163735),
                visualDensity: VisualDensity.compact,
                padding: EdgeInsets.zero,
                labelPadding: const EdgeInsets.symmetric(horizontal: 6),
                labelStyle: TextStyle(
                  color: count == _visibleDays ? calendarAccent : null,
                ),
                onSelected: (_) => setState(() => _visibleDays = count),
              ),
            if (_isAdmin && _masters.isNotEmpty)
              PopupMenuButton<int>(
                tooltip: 'Обрати майстра',
                icon: const Icon(Icons.person_outline),
                initialValue: _masterId,
                onSelected: (value) => setState(() => _masterId = value),
                itemBuilder: (context) => [
                  for (final master in _masters)
                    if (master['server_id'] is int)
                      PopupMenuItem(
                        value: master['server_id'] as int,
                        child: Text(master['name']?.toString() ?? 'Майстер'),
                      ),
                ],
              ),
          ],
        ),
      ),
    );
  }

  void _jumpTo(DateTime date) {
    final day = _startOfDay(date);
    setState(() {
      _weekStart = day;
      _visibleStart = day;
    });
    unawaited(_reloadCache());
  }

  Future<void> _pickCalendarDate() async {
    final chosen = await showDatePicker(
      context: context,
      initialDate: _visibleStart,
      firstDate: DateTime(2020),
      lastDate: DateTime(2035, 12, 31),
      locale: const Locale('uk'),
    );
    if (chosen != null && mounted) _jumpTo(chosen);
  }

  Future<void> _showAppointmentActions(CalendarAppointment item) async {
    final action = await _showEventActions(
      title: item.clientName,
      detail: '${item.startTime} · ${item.service} · ${item.durationMin} хв',
      syncError: item.syncError,
    );
    if (!mounted) return;
    if (action == 'edit') {
      await _editAppointment(item);
    } else if (action == 'delete') {
      await _deleteAppointment(item);
    }
  }

  Future<void> _showBreakActions(CalendarBreak item) async {
    final action = await _showEventActions(
      title: item.label,
      detail: '${item.startTime} – ${item.endTime}',
      syncError: item.syncError,
    );
    if (!mounted) return;
    if (action == 'edit') {
      await _editBreak(item);
    } else if (action == 'delete') {
      await _deleteBreak(item);
    }
  }

  Future<String?> _showEventActions({
    required String title,
    required String detail,
    String? syncError,
  }) =>
      showModalBottomSheet<String>(
        context: context,
        showDragHandle: true,
        builder: (context) => SafeArea(
          child: SingleChildScrollView(
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                ListTile(
                  title: Text(title),
                  subtitle: Text(
                    syncError == null ? detail : '$detail\n$syncError',
                  ),
                ),
                ListTile(
                  leading: const Icon(Icons.edit_outlined),
                  title: const Text('Редагувати'),
                  onTap: () => Navigator.pop(context, 'edit'),
                ),
                ListTile(
                  leading: const Icon(Icons.delete_outline),
                  title: const Text('Видалити'),
                  onTap: () => Navigator.pop(context, 'delete'),
                ),
              ],
            ),
          ),
        ),
      );

  Future<void> _addAppointment({DateTime? date, TimeOfDay? time}) async {
    if (_masterId == null) {
      _showMessage('Спочатку синхронізуйте список майстрів');
      return;
    }
    await _editAppointment(
      null,
      initialDate: date ?? _visibleStart,
      initialTime: time,
    );
  }

  Future<void> _editAppointment(
    CalendarAppointment? appointment, {
    DateTime? initialDate,
    TimeOfDay? initialTime,
  }) async {
    final masterId = appointment?.masterId ?? _masterId;
    if (masterId == null) {
      _showMessage('Не вдалося визначити майстра для запису');
      return;
    }
    final draft = await showDialog<AppointmentDraft>(
      context: context,
      barrierDismissible: false,
      builder: (_) => AppointmentEditor(
        database: widget.syncService.database,
        initialDate: initialDate ??
            DateTime.tryParse(appointment?.date ?? '') ??
            DateTime.now(),
        initialTime: initialTime,
        appointment: appointment,
        onSaveWeekly: appointment == null
            ? (draft) async {
                await widget.syncService.saveWeeklyAppointments(
                  dates: draft.weeklyDates!,
                  masterId: masterId,
                  clientName: draft.clientName,
                  phone: draft.phone,
                  service: draft.service,
                  serviceIds: draft.serviceIds,
                  clientId: draft.clientId,
                  startTime: draft.startTime,
                  durationMin: draft.durationMin,
                  notes: draft.notes,
                  appointmentStatus: draft.status,
                );
              }
            : null,
      ),
    );
    if (draft == null || !mounted) return;
    if (draft.weeklyDates case final dates?) {
      await _reloadCache();
      final count = dates.items.length;
      _showMessage(widget.syncService.status.value.isOnline
          ? 'Записів збережено на телефоні: $count. Синхронізуємо…'
          : 'Записів збережено на телефоні: $count. Надішлемо, коли з’явиться мережа.');
      return;
    }
    final conflict = _findLocalConflict(draft, masterId, appointment?.localId);
    if (conflict != null) {
      final continueSaving = await showDialog<bool>(
        context: context,
        builder: (context) => AlertDialog(
          title: const Text('Час може бути зайнятий'),
          content: Text(
            'У кеші є подія «${conflict.clientName}» на цей час. Календар може бути застарілим; сервер перевірить час під час синхронізації. Зберегти запис на телефоні?',
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(context, false),
              child: const Text('Перевірити пізніше'),
            ),
            FilledButton(
              onPressed: () => Navigator.pop(context, true),
              child: const Text('Зберегти на телефоні'),
            ),
          ],
        ),
      );
      if (continueSaving != true) return;
    }
    await widget.syncService.saveAppointment(
      existing: appointment,
      masterId: masterId,
      clientName: draft.clientName,
      phone: draft.phone,
      service: draft.service,
      serviceIds: draft.serviceIds,
      clientId: draft.clientId,
      date: draft.date,
      startTime: draft.startTime,
      durationMin: draft.durationMin,
      notes: draft.notes,
      appointmentStatus: draft.status,
    );
    await _reloadCache();
    _showMessage(
      widget.syncService.status.value.isOnline
          ? 'Збережено на телефоні. Синхронізуємо з хмарою…'
          : 'Збережено на телефоні. Надішлемо, коли з’явиться мережа.',
    );
  }

  Future<void> _deleteAppointment(CalendarAppointment appointment) async {
    final accepted = await showDialog<bool>(
      context: context,
      builder: (context) => AlertDialog(
        title: const Text('Видалити запис?'),
        content: Text(
          'Запис для ${appointment.clientName} буде видалено з календаря.',
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(context, false),
            child: const Text('Скасувати'),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(context, true),
            child: const Text('Видалити'),
          ),
        ],
      ),
    );
    if (accepted != true) return;
    await widget.syncService.deleteAppointment(appointment);
    await _reloadCache();
    _showMessage(
      widget.syncService.status.value.isOnline
          ? 'Запис видалено з телефона. Синхронізуємо…'
          : 'Запис видалено з телефона. Зміна надішлеться після відновлення мережі.',
    );
  }

  Future<void> _addBreak() => _editBreak(null, initialDate: _visibleStart);

  Future<void> _editBreak(CalendarBreak? item, {DateTime? initialDate}) async {
    final masterId = item?.masterId ?? _masterId;
    if (masterId == null) {
      _showMessage('Спочатку синхронізуйте список майстрів');
      return;
    }
    final draft = await showDialog<BreakDraft>(
      context: context,
      builder: (_) => BreakEditor(
        initialDate: initialDate ??
            DateTime.tryParse(item?.date ?? '') ??
            DateTime.now(),
        item: item,
      ),
    );
    if (draft == null || !mounted) return;
    await widget.syncService.saveBreak(
      existing: item,
      masterId: masterId,
      date: draft.date,
      startTime: draft.startTime,
      endTime: draft.endTime,
      label: draft.label,
    );
    await _reloadCache();
    _showMessage(
      widget.syncService.status.value.isOnline
          ? 'Час збережено на телефоні. Синхронізуємо…'
          : 'Час збережено на телефоні. Надішлемо після відновлення мережі.',
    );
  }

  Future<void> _deleteBreak(CalendarBreak item) async {
    final accepted = await showDialog<bool>(
      context: context,
      builder: (context) => AlertDialog(
        title: const Text('Видалити блокування?'),
        content: Text('«${item.label}» буде видалено з календаря.'),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(context, false),
            child: const Text('Скасувати'),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(context, true),
            child: const Text('Видалити'),
          ),
        ],
      ),
    );
    if (accepted != true) return;
    await widget.syncService.deleteBreak(item);
    await _reloadCache();
    _showMessage('Блокування видалено з телефона.');
  }

  CalendarAppointment? _findLocalConflict(
    AppointmentDraft draft,
    int masterId,
    String? excludedLocalId,
  ) {
    final start = _minutes(draft.startTime);
    final end = start + draft.durationMin;
    for (final item in _schedule.appointments) {
      if (item.masterId != masterId ||
          item.date != draft.date ||
          item.localId == excludedLocalId) {
        continue;
      }
      final otherStart = _minutes(item.startTime);
      if (start < otherStart + item.durationMin && end > otherStart) {
        return item;
      }
    }
    for (final item in _schedule.breaks) {
      if (item.masterId != masterId || item.date != draft.date) {
        continue;
      }
      if (start < _minutes(item.endTime) && end > _minutes(item.startTime)) {
        return CalendarAppointment(
          localId: item.localId,
          serverId: item.serverId,
          masterId: item.masterId,
          clientName: item.label,
          service: 'Зайнятий час',
          serviceIds: const [],
          date: item.date,
          startTime: item.startTime,
          durationMin: _minutes(item.endTime) - _minutes(item.startTime),
          status: 'scheduled',
          version: item.version,
          isPending: item.isPending,
        );
      }
    }
    return null;
  }

  Future<void> _enableReplicaPhone() async {
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (dialog) => AlertDialog(
        title: const Text('Це додатковий телефон?'),
        content: const Text(
          'На додатковому телефоні календар оновлюється з хмари. '
          'Не обирайте цей режим на телефоні Оксани.',
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(dialog, false),
            child: const Text('Назад'),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(dialog, true),
            child: const Text('Підтвердити'),
          ),
        ],
      ),
    );
    if (confirmed != true || !mounted) return;
    try {
      final enabled = await widget.syncService.database.enableReplicaPhone();
      if (!mounted || !enabled) return;
      setState(() => _replicaPhone = true);
      unawaited(widget.syncService.syncNow());
    } catch (_) {
      _showMessage('Не вдалося зберегти режим додаткового телефона.');
    }
  }

  Future<void> _enablePrimaryPhone() async {
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (dialog) => AlertDialog(
        title: const Text('Це телефон Оксани?'),
        content: const Text(
          'Календар і клієнти на цьому телефоні стануть основною базою. '
          'Зміни, зроблені у вебверсії або на іншому телефоні, сюди не завантажуватимуться.',
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(dialog, false),
            child: const Text('Назад'),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(dialog, true),
            child: const Text('Зробити основним'),
          ),
        ],
      ),
    );
    if (confirmed != true || !mounted) return;
    try {
      final enabled = await widget.syncService.database.enablePrimaryPhone();
      if (!mounted) return;
      if (enabled) setState(() => _primaryPhone = true);
      _showMessage(enabled
          ? 'Це основний телефон'
          : 'Спочатку потрібна одна успішна синхронізація.');
    } catch (_) {
      _showMessage('Не вдалося зберегти режим основного телефона.');
    }
  }

  void _showMessage(String message) {
    if (!mounted) return;
    ScaffoldMessenger.of(context)
        .showSnackBar(SnackBar(content: Text(message)));
  }

  DateTime _startOfDay(DateTime value) =>
      DateTime(value.year, value.month, value.day);

  String _formatDate(DateTime value) => DateFormat('dd.MM').format(value);

  int _minutes(String value) {
    final parts = value.split(':');
    return (int.tryParse(parts.first) ?? 0) * 60 +
        (parts.length > 1 ? int.tryParse(parts[1]) ?? 0 : 0);
  }
}
