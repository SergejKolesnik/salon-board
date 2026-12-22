import 'dart:async';

import 'package:connectivity_plus/connectivity_plus.dart';
import 'package:dio/dio.dart';
import 'package:flutter/foundation.dart';

import '../../features/calendar/calendar_models.dart';
import '../../features/calendar/weekly_appointment_dates.dart';
import '../api/api_client.dart';
import '../db/local_database.dart';
import '../db/phone_snapshot.dart';
import 'sync_status.dart';

/// Coordinates local-first writes, durable retries, and server reconciliation.
class SyncService {
  SyncService({required ApiClient apiClient, required LocalDatabase database})
      : _apiClient = apiClient,
        _database = database {
    _initConnectivity();
  }

  final ApiClient _apiClient;
  final LocalDatabase _database;
  final Connectivity _connectivity = Connectivity();
  StreamSubscription<List<ConnectivityResult>>? _connectivitySub;
  Timer? _reconnectTimer;
  Timer? _retryTimer;
  Duration _retryDelay = const Duration(seconds: 15);
  Future<void>? _activeSync;
  bool _syncAgain = false;
  bool _wasOnline = false;

  final ValueNotifier<SyncStatus> status = ValueNotifier(
    const SyncStatus(isOnline: false, isSyncing: false),
  );

  LocalDatabase get database => _database;

  bool _checking = false;
  DateTime? _lastAttempt;

  /// Compare a separate server snapshot without importing it or advancing sync.
  Future<String> checkMirror({bool automatic = false}) async {
    if (_checking) return 'Звірка вже триває';
    _checking = true;
    try {
      if (await _database.isReplicaPhone()) return 'Додатковий телефон';
      final now = DateTime.now().toUtc();
      final previous = DateTime.tryParse(await _database.getMeta('mirror_checked') ?? '');
      if (automatic && ((previous != null && now.difference(previous).inHours < 24) ||
          (_lastAttempt != null && now.difference(_lastAttempt!).inMinutes < 30))) return '';
      if (await _database.pendingCount() != 0) return 'Спочатку завершіть відправлення змін';
      _lastAttempt = now;
      final revision = status.value.syncRevision;
      final remote = await _apiClient.bootstrap();
      final snapshot = await _database.capturePhone();
      final tables = snapshot['tables'] as Map;
      if ((tables['pending_changes'] as List).isNotEmpty ||
          (tables['in_flight_changes'] as List).isNotEmpty ||
          status.value.syncRevision != revision || status.value.isSyncing) {
        return 'Дані змінилися під час звірки. Повторіть пізніше';
      }
      final report = comparePhone(snapshot,remote);
      await _database.recordSyncEvent(eventType:'mirror',description:report);
      await _database.setMeta('mirror_checked',now.toIso8601String());
      return report;
    } catch (_) {
      const message = 'Звірку не завершено. Повторіть пізніше';
      await _database.recordSyncEvent(eventType:'mirror_error',description:message);
      return message;
    } finally {
      _checking = false;
    }
  }

  Future<void> hydrate() async {
    final lastSyncAt = await _database.loadLastSyncAt();
    final pendingCount = await _database.pendingCount();
    final failedCount = await _database.failedCount();
    status.value = status.value.copyWith(
      lastSyncAt: lastSyncAt,
      pendingCount: pendingCount,
      failedCount: failedCount,
      clearLastSyncAt: lastSyncAt == null,
    );
  }

  Future<Map<String, Object?>> accountProfile() => _database.accountProfile();

  Future<void> setAccountProfile(String role, int? masterId) async {
    await _database.setAccountProfile(role, masterId);
    await hydrate();
  }

  Future<CalendarAppointment> saveAppointment({
    required CalendarAppointment? existing,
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
    required String appointmentStatus,
  }) async {
    final appointment = await _database.saveAppointment(
      localId: existing?.localId,
      serverId: existing?.serverId,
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
      status: appointmentStatus,
      baseVersion: existing?.version,
    );
    await _refreshQueueCounts();
    if (status.value.isOnline) unawaited(syncNow());
    return appointment;
  }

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
    required String appointmentStatus,
  }) async {
    final appointments = await _database.saveWeeklyAppointments(
      dates: dates,
      masterId: masterId,
      clientName: clientName,
      phone: phone,
      service: service,
      serviceIds: serviceIds,
      clientId: clientId,
      startTime: startTime,
      durationMin: durationMin,
      notes: notes,
      status: appointmentStatus,
    );
    await _refreshQueueCounts();
    if (status.value.isOnline) unawaited(syncNow());
    return appointments;
  }

  Future<void> deleteAppointment(CalendarAppointment appointment) async {
    await _database.deleteAppointment(appointment);
    await _refreshQueueCounts();
    if (status.value.isOnline) unawaited(syncNow());
  }

  Future<CalendarBreak> saveBreak({
    required CalendarBreak? existing,
    required int masterId,
    required String date,
    required String startTime,
    required String endTime,
    required String label,
  }) async {
    final item = await _database.saveBreak(
      localId: existing?.localId,
      serverId: existing?.serverId,
      masterId: masterId,
      date: date,
      startTime: startTime,
      endTime: endTime,
      label: label,
      baseVersion: existing?.version,
    );
    await _refreshQueueCounts();
    if (status.value.isOnline) unawaited(syncNow());
    return item;
  }

  Future<void> deleteBreak(CalendarBreak item) async {
    await _database.deleteBreak(item);
    await _refreshQueueCounts();
    if (status.value.isOnline) unawaited(syncNow());
  }

  Future<void> syncNow() {
    final active = _activeSync;
    if (active != null) {
      _syncAgain = true;
      return active;
    }
    _retryTimer?.cancel();
    _retryTimer = null;
    final future = _runQueuedSync().whenComplete(() => _activeSync = null);
    _activeSync = future;
    return future;
  }

  Future<void> _runQueuedSync() async {
    do {
      _syncAgain = false;
      await _runSync();
    } while (_syncAgain && status.value.isOnline && _retryTimer == null);
    if (status.value.isOnline && status.value.error == null &&
        status.value.pendingCount == 0 && !_syncAgain) {
      unawaited(checkMirror(automatic: true).then<void>((_) {}, onError: (Object _) {}));
    }
  }

  /// Retries server-rejected changes that do not have an unresolved conflict.
  Future<void> retryFailedChanges() async {
    final retried = await _database.retryFailedChanges();
    await _refreshQueueCounts();
    if (retried > 0) {
      await _database.recordSyncEvent(
        eventType: 'retry',
        description: 'Повторно поставлено в чергу: $retried',
      );
    }
    await syncNow();
  }

  Future<void> _runSync({bool retriedAfterSessionRefresh = false}) async {
    if (!status.value.isOnline) {
      await _refreshQueueCounts();
      return;
    }
    status.value = status.value.copyWith(
      isSyncing: true,
      clearError: true,
      clearMessage: true,
    );
    var pushedCount = 0;
    try {
      final pending = await _database.preparePushBatch();
      if (pending.isNotEmpty) {
        final pushResult = await _apiClient.push(pending);
        await _database.applyPushResult(pushResult, sentBatch: pending);
        _notifyLocalDataChanged();
        if (await _database.hasReadyUnsentChanges()) _syncAgain = true;
        pushedCount = ((pushResult['mappings'] as Map?)?.values ?? const [])
            .whereType<List>()
            .fold<int>(0, (sum, values) => sum + values.length);
      }

      final lastSyncAt = await _database.loadLastSyncAt();
      if (lastSyncAt == null) {
        await _database.saveBootstrap(await _apiClient.bootstrap());
      } else {
        await _database.applyPull(
          await _apiClient.pull(
            lastSyncAt.toUtc().toIso8601String(),
            conflictIds: await _database.pendingAppointmentConflictIds(),
          ),
        );
      }

      _notifyLocalDataChanged();
      final pendingCount = await _database.pendingCount();
      final failedCount = await _database.failedCount();
      final lastSuccessfulSync = await _database.loadLastSyncAt();
      _retryTimer?.cancel();
      _retryTimer = null;
      _retryDelay = const Duration(seconds: 15);
      await _database.recordSyncEvent(
        eventType: 'sync_completed',
        description: 'Отримано актуальні дані із сервера',
      );
      status.value = status.value.copyWith(
        isSyncing: false,
        lastSyncAt: lastSuccessfulSync,
        pendingCount: pendingCount,
        failedCount: failedCount,
        message: failedCount > 0
            ? 'Є зміни, які потребують уваги'
            : pushedCount > 0
                ? 'Зміни синхронізовано з хмарою'
                : 'Розклад оновлено',
        clearError: true,
      );
    } catch (error) {
      var displayError = error;
      var isUnauthorized =
          error is DioException && error.response?.statusCode == 401;
      if (isUnauthorized && !retriedAfterSessionRefresh) {
        try {
          final profile = await _database.accountProfile();
          final expectedMasterId = profile['master_id'] as int?;
          if (profile['role'] != 'master' || expectedMasterId == null) {
            throw StateError('Немає локального профілю для відновлення сесії.');
          }
          // Refresh only the pinned identity. A cloud change is not a local
          // account switch and must never clear the calendar or the outbox.
          await _apiClient.openMobileSession(
              expectedMasterId: expectedMasterId);
          await _runSync(retriedAfterSessionRefresh: true);
          return;
        } catch (sessionError) {
          displayError = sessionError;
          isUnauthorized = false;
        }
      }
      final counts = await _readQueueCounts();
      final isQueuedMutationConflict = displayError is StateError &&
          displayError.toString().contains('несинхронізовані');
      final syncErrorMessage = isUnauthorized
          ? 'Не вдалося відновити мобільний доступ. Локальні зміни збережені.'
          : isQueuedMutationConflict
              ? displayError.toString().replaceFirst('Bad state: ', '')
              : 'Не вдалося синхронізувати: ${_describeSyncError(displayError)}. Локальні зміни збережені й будуть надіслані пізніше.';
      status.value = status.value.copyWith(
        isSyncing: false,
        pendingCount: counts.$1,
        failedCount: counts.$2,
        error: syncErrorMessage,
        clearMessage: true,
      );
      await _database.recordSyncEvent(
        eventType: 'sync_error',
        description: isUnauthorized
            ? 'Не вдалося відновити мобільний доступ'
            : isQueuedMutationConflict
                ? syncErrorMessage
                : 'Збій синхронізації: ${_describeSyncError(displayError)}; локальні дані збережені',
      );
      if (!isUnauthorized &&
          !isQueuedMutationConflict &&
          _isTransientSyncError(displayError)) {
        _scheduleSyncRetry();
      }
    }
  }

  void _notifyLocalDataChanged() {
    status.value = status.value.copyWith(
      syncRevision: status.value.syncRevision + 1,
    );
  }

  Future<void> _refreshQueueCounts() async {
    final counts = await _readQueueCounts();
    status.value = status.value.copyWith(
      pendingCount: counts.$1,
      failedCount: counts.$2,
    );
  }

  Future<(int, int)> _readQueueCounts() async =>
      (await _database.pendingCount(), await _database.failedCount());

  bool _isTransientSyncError(Object error) {
    if (error is! DioException) return false;
    final statusCode = error.response?.statusCode;
    if (statusCode != null) {
      return statusCode == 408 || statusCode == 429 || statusCode >= 500;
    }
    return switch (error.type) {
      DioExceptionType.connectionTimeout ||
      DioExceptionType.sendTimeout ||
      DioExceptionType.receiveTimeout ||
      DioExceptionType.connectionError =>
        true,
      _ => false,
    };
  }

  String _describeSyncError(Object error) {
    if (error is DioException) {
      final statusCode = error.response?.statusCode;
      if (statusCode != null) {
        return switch (statusCode) {
          401 => 'сервер не прийняв сесію (HTTP 401)',
          403 => 'сервер відхилив запит (HTTP 403)',
          408 => 'сервер перервав запит (HTTP 408)',
          429 => 'сервер тимчасово обмежив запити (HTTP 429)',
          >= 500 => 'сервер тимчасово недоступний (HTTP $statusCode)',
          _ => 'помилка відповіді сервера (HTTP $statusCode)',
        };
      }
      return switch (error.type) {
        DioExceptionType.connectionTimeout =>
          'час з’єднання із сервером вичерпано',
        DioExceptionType.sendTimeout => 'не вдалося вчасно надіслати запит',
        DioExceptionType.receiveTimeout =>
          'сервер не відповів упродовж 90 секунд',
        DioExceptionType.connectionError => 'немає з’єднання із сервером',
        _ => 'мережевий збій (${error.type.name})',
      };
    }
    return 'неочікувана помилка обміну із сервером';
  }

  void _scheduleSyncRetry() {
    if (!status.value.isOnline || _retryTimer != null) return;
    final delay = _retryDelay;
    _retryTimer = Timer(delay, () {
      _retryTimer = null;
      if (status.value.isOnline) unawaited(syncNow());
    });
    _retryDelay = Duration(
      seconds: _retryDelay.inSeconds >= 60 ? 120 : _retryDelay.inSeconds * 2,
    );
  }

  Future<void> dispose() async {
    _reconnectTimer?.cancel();
    _retryTimer?.cancel();
    await _connectivitySub?.cancel();
    status.dispose();
  }

  Future<void> _initConnectivity() async {
    final initial = await _connectivity.checkConnectivity();
    _setConnectivity(initial);
    _connectivitySub = _connectivity.onConnectivityChanged.listen(
      _setConnectivity,
    );
  }

  void _setConnectivity(List<ConnectivityResult> results) {
    final isOnline = results.any((result) => result != ConnectivityResult.none);
    final reconnected = isOnline && !_wasOnline;
    _wasOnline = isOnline;
    status.value = status.value.copyWith(isOnline: isOnline);
    if (!isOnline) {
      _retryTimer?.cancel();
      _retryTimer = null;
    }
    if (reconnected) {
      _reconnectTimer?.cancel();
      _retryDelay = const Duration(seconds: 15);
      _reconnectTimer = Timer(const Duration(seconds: 1), () {
        unawaited(syncNow());
      });
    }
  }
}
